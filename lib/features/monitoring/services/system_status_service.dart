import 'dart:async';
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:sqflite/sqflite.dart';
import '../../../core/database/database_helper.dart';
import '../../../core/network/dio_client.dart';
import '../models/system_status.dart';
import '../../sync/services/background_sync_service.dart';
import '../../printer/services/printer_service.dart';
import '../../sync/services/init_service.dart';
import '../../../core/storage/local_storage_repository.dart';
import '../../sync/services/database_maintenance_service.dart';
import '../../../core/utils/print_log_helper.dart';
import '../../../main.dart';

final systemStatusProvider = StateNotifierProvider<SystemStatusNotifier, SystemStatus>((ref) {
  final dio = ref.watch(dioProvider);
  final syncService = ref.watch(backgroundSyncProvider);
  final printerService = ref.watch(printerServiceProvider);
  final initService = ref.watch(initServiceProvider);
  final storage = ref.watch(localStorageProvider);
  return SystemStatusNotifier(dio, syncService, printerService, initService, storage);
});

class SystemStatusNotifier extends StateNotifier<SystemStatus> {
  final Dio _dio;
  final BackgroundSyncService _syncService;
  final PrinterService _printerService;
  final InitService _initService;
  final LocalStorageRepository _storage;
  Timer? _timer;
  DateTime? _lastConfigSync;
  // Último estado conocido de la impresora (null = aún no se ha consultado)
  bool? _lastPrinterConnected;

  SystemStatusNotifier(this._dio, this._syncService, this._printerService, this._initService, this._storage) : super(SystemStatus()) {
    _initMonitoring();
  }

  // ---- Control del chequeo de red ----
  // Con la SIM suspendida los datos quedan "conectados" pero sin respuesta y las
  // búsquedas DNS se cuelgan. Para no acumularlas:
  //  - el chequeo de internet se hace cada 30 s;
  //  - flag _internetCheckInFlight: si al cumplirse los 30 s el chequeo anterior
  //    sigue en curso, no se envía otro;
  //  - además DnsGuard (interceptor de Dio) no lanza una búsqueda DNS nueva
  //    mientras la anterior al mismo servidor no haya terminado de verdad.
  static const _pingTimeout = Duration(seconds: 3);
  static const _pingInterval = Duration(seconds: 30);
  bool _isCheckingStatus = false;
  bool _internetCheckInFlight = false;
  DateTime _lastPingStartAt = DateTime.fromMillisecondsSinceEpoch(0);
  bool _lastOnline = false;
  bool _hasNetwork = true;
  bool _hasLocalNetwork = false;
  DateTime _nextCameraCheckAt = DateTime.fromMillisecondsSinceEpoch(0);
  bool _lastCameraConnected = false;

  void _initMonitoring() {
    // Escuchar cambios de red nativos
    Connectivity().onConnectivityChanged.listen((List<ConnectivityResult> results) {
      _applyConnectivity(results);
      if (_hasNetwork) {
        // Volvió la red: chequear ya (el flag evita encolar si hay uno en curso)
        _lastPingStartAt = DateTime.fromMillisecondsSinceEpoch(0);
        _checkAllStatuses();
      } else if (mounted) {
        _setOnline(false, 'sin red');
        state = state.copyWith(isInternetConnected: false);
      }
    });
    Connectivity().checkConnectivity().then(_applyConnectivity).catchError((_) {});

    // Validar inicialmente
    _checkAllStatuses();

    // Loop cada 5 s para impresora y pendientes; internet solo cada 30 s
    _timer = Timer.periodic(const Duration(seconds: 5), (_) {
      _checkAllStatuses();
    });
  }

  void _applyConnectivity(List<ConnectivityResult> results) {
    _hasNetwork = results.isNotEmpty &&
        !results.every((r) => r == ConnectivityResult.none);
    _hasLocalNetwork = results.contains(ConnectivityResult.ethernet) ||
        results.contains(ConnectivityResult.wifi);
  }

  Future<void> _checkAllStatuses() async {
    if (_isCheckingStatus) return; // no acumular ciclos si uno se demora
    _isCheckingStatus = true;
    try {
      // 1. Lo local primero: la impresora no depende de la red
      final isPrinterConnected = await _checkPrinter();
      await _onPrinterStatus(isPrinterConnected);
      final isPmrConnected = await _checkPmr();
      final pendingCount = await _checkPendingTransactions();
      if (mounted) {
        state = state.copyWith(
          isPrinterConnected: isPrinterConnected,
          isPmrConnected: isPmrConnected,
          pendingTransactions: pendingCount,
        );
      }

      // 2. Red: cada 30 s y solo si el chequeo anterior ya terminó
      final now = DateTime.now();
      bool isOnline = _lastOnline;
      if (!_hasNetwork) {
        isOnline = false;
      } else if (now.difference(_lastPingStartAt) >= _pingInterval) {
        isOnline = await _checkInternetPing();
      }

      if (isOnline) {
        if (_lastConfigSync == null || now.difference(_lastConfigSync!).inMinutes >= 5) {
          _lastConfigSync = now;
          try {
            await _initService.initializePOS();
          } catch (e) {
            // Ignorar silenciosamente errores de red en background
          }
        }
      }

      final isCameraConnected = await _checkCameraPing();

      if (mounted) {
        state = state.copyWith(
          isInternetConnected: isOnline,
          isCameraConnected: isCameraConnected,
        );
      }
    } finally {
      _isCheckingStatus = false;
    }
  }

  void _setOnline(bool online, String detail) {
    if (online != _lastOnline) {
      PrintLogHelper.logNetworkEvent(online, detail);
    }
    _lastOnline = online;
  }

  Future<bool> _checkInternetPing() async {
    // Flag: si el chequeo anterior sigue en curso no se envía otro
    if (_internetCheckInFlight) return _lastOnline;
    _internetCheckInFlight = true;
    _lastPingStartAt = DateTime.now();
    try {
      return await _doInternetPing();
    } finally {
      _internetCheckInFlight = false;
    }
  }

  Future<bool> _doInternetPing() async {
    try {
      final request = Options(
        method: 'GET',
        sendTimeout: _pingTimeout,
        receiveTimeout: _pingTimeout,
      ).compose(_dio.options, '/user');
      request.connectTimeout = _pingTimeout;
      final response = await _dio.fetch(request);

      // Detección de Captive Portal: SIM card interceptó y devolvió HTML con 200 OK
      final contentType = response.headers.value('content-type') ?? '';
      if (contentType.contains('text/html') ||
         (response.data is String && (response.data as String).toLowerCase().contains('<html'))) {
        _setOnline(false, 'portal de la operadora');
        return false;
      }

      final isOnline = (response.statusCode ?? 0) < 500;
      _setOnline(isOnline, 'HTTP ${response.statusCode}');
      if (isOnline) {
        _syncService.syncPendingData();
      }
      return isOnline;
    } catch (e) {
      if (e is DioException && e.response != null) {
        // Redirección de la SIM o HTML inyectado como error
        final contentType = e.response?.headers.value('content-type') ?? '';
        final isHtml = contentType.contains('text/html') ||
                       (e.response?.data is String && (e.response?.data as String).toLowerCase().contains('<html'));
        final code = e.response?.statusCode ?? 0;

        if (code == 302 || isHtml) {
          _setOnline(false, 'portal de la operadora');
          return false; // Es la SIM bloqueando, no hay internet real
        }
        if (code >= 500) {
          _setOnline(false, 'HTTP $code');
          return false; // Servidor con error: no intentar sincronizar
        }

        // Si es 401, 404, 422, etc, el servidor Laravel respondió, por lo que SÍ hay internet
        _setOnline(true, 'HTTP $code');
        _syncService.syncPendingData();
        return true;
      }
      _setOnline(false, e is DioException ? e.type.name : 'error');
      return false;
    }
  }

  Future<bool> _checkPrinter() async {
    try {
      return await _printerService.pingPrinter();
    } catch (_) {
      return false;
    }
  }

  /// Fuerza un chequeo inmediato de la impresora
  Future<bool> checkPrinterNow() async {
    final isConnected = await _checkPrinter();
    await _onPrinterStatus(isConnected);
    if (mounted) {
      state = state.copyWith(isPrinterConnected: isConnected);
    }
    return isConnected;
  }

  /// Registra la trama RC175 (desconexión) / RC176 (conexión) cuando cambia el
  /// estado de la impresora. Si al arrancar ya está desconectada, se registra
  /// la desconexión; si arranca conectada no se registra nada.
  Future<void> _onPrinterStatus(bool isConnected) async {
    final previous = _lastPrinterConnected;
    if (previous == isConnected) return;
    _lastPrinterConnected = isConnected;
    if (previous == null && isConnected) return;

    final now = DateTime.now();
    if (!isConnected) _showPrinterDisconnectedSnackBar(now);

    await PrintLogHelper.logPrinterEvent(isConnected, now);
    try {
      final db = await DatabaseHelper.instance.database;
      await db.insert('printer_events', {
        'type_code': isConnected ? 'RC176' : 'RC175',
        'created_at': now.toIso8601String(),
        'cashier_id': await _storage.getActiveCashierId(),
        'pos_location_id': await _storage.getPosLocationId(),
        'status': 'pending',
      });
    } catch (e) {
      await PrintLogHelper.logDbError('printer_events: $e');
    }
  }

  void _showPrinterDisconnectedSnackBar(DateTime at) {
    String two(int n) => n.toString().padLeft(2, '0');
    final stamp =
        '${two(at.hour)}:${two(at.minute)}:${two(at.second)} ${two(at.day)}/${two(at.month)}/${at.year}';
    scaffoldMessengerKey.currentState
      ?..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(
        content: Text('DC-$stamp',
            style: const TextStyle(fontWeight: FontWeight.bold)),
        backgroundColor: const Color(0xFF6642F8),
        behavior: SnackBarBehavior.floating,
        duration: const Duration(seconds: 5),
      ));
  }

  Future<bool> _checkPmr() async {
    return false;
  }

  Future<bool> _checkCameraPing() async {
    // La cámara está en la red local: sin WiFi/Ethernet la petición saldría por
    // los datos 4G (tráfico inútil, y sin respuesta si la SIM está suspendida)
    if (!_hasLocalNetwork) return false;
    final now = DateTime.now();
    if (now.isBefore(_nextCameraCheckAt)) return _lastCameraConnected;
    _nextCameraCheckAt = now.add(const Duration(seconds: 30));
    try {
      final request = Options(
        method: 'GET',
        sendTimeout: const Duration(seconds: 2),
        receiveTimeout: const Duration(seconds: 2),
      ).compose(_dio.options, 'http://192.168.1.101'); // IP placeholder
      request.connectTimeout = const Duration(seconds: 2);
      final response = await _dio.fetch(request);
      _lastCameraConnected = (response.statusCode ?? 0) < 500;
    } catch (_) {
      _lastCameraConnected = false;
    }
    return _lastCameraConnected;
  }

  Future<int> _checkPendingTransactions() async {
    try {
      final db = await DatabaseHelper.instance.database;
      final result = await db.rawQuery('SELECT COUNT(*) as count FROM transactions WHERE status = ?', ['pending']);
      return Sqflite.firstIntValue(result) ?? 0;
    } catch (e) {
      return 0;
    }
  }

  Future<void> forceCheckPendingTransactions() async {
    final count = await _checkPendingTransactions();
    if (mounted) {
      state = state.copyWith(pendingTransactions: count);
    }
  }



  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }
}
