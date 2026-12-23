import 'dart:async';
import 'dart:typed_data';
import 'package:flutter/services.dart';
import '../../auth/providers/auth_providers.dart';
import '../../../core/utils/currency_formatter.dart';
import 'package:flutter_thermal_printer/flutter_thermal_printer.dart';
import 'package:flutter_thermal_printer/utils/printer.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'epson_epos_service.dart';
import '../../../core/utils/print_log_helper.dart';

/// Servicio de impresión térmica POS vía USB.
/// Detecta automáticamente si hay una impresora Epson (vendor 0x04B8) y usa
/// USB Host API directo. Para otras impresoras usa flutter_thermal_printer.
class PrinterService {
  /// Fondo de caja fijo, informativo en los tiquetes (no afecta cálculos de cuadre).
  static const double _kFondoCaja = 5.00;

  final FlutterThermalPrinter _printer = FlutterThermalPrinter.instance;
  final EpsonEposService _epsonService = EpsonEposService();
  Printer? _connectedPrinter;
  static const _platform = MethodChannel('co.Juana.usb/status');

  int? _lastVendorId;
  int? _lastProductId;

  Future<bool> checkHardwareConnection() async {
    try {
      /*
      // INTENTO DE FIX (Retirado temporalmente): 
      // 1208 (0x04B8) es Epson. Usamos Epson por defecto para evitar hacer match 
      // con la impresora interna de la tablet (clase 7) cuando _lastVendorId es null en el arranque.
      final bool isConnected =
          await _platform.invokeMethod('isUsbDeviceConnected', {
        'vendorId': _lastVendorId ?? 1208, 
        'productId': _lastProductId ?? -1,
      });
      return isConnected;
      */

      // Lógica original (Con el problema de caché de la tablet interna)
      final bool isConnected =
          await _platform.invokeMethod('isUsbDeviceConnected', {
        'vendorId': _lastVendorId ?? -1,
        'productId': _lastProductId ?? -1,
      });
      return isConnected;
    } catch (e) {
      print('DEBUG: Error native check: $e');
      return false; // NUNCA asumir true si hay error, para no ocultar la desconexión
    }
  }

  // Vendor ID 1208 = 0x04B8 = Seiko Epson Corp.
  Future<bool> _isEpsonConnected() async {
    try {
      return await _platform.invokeMethod('isUsbDeviceConnected', {
        'vendorId':
            -1, // -1 detecta tanto Epson como impresoras genéricas Clase 7
        'productId': -1,
      });
    } catch (_) {
      return false;
    }
  }

  // ==================== Gestión de conexión ====================

  Future<List<Printer>> scanUsbPrinters() async {
    print('DEBUG: Inciando escaneo de impresoras USB...');
    final completer = Completer<List<Printer>>();

    // Iniciar escaneo nativo
    _printer.getPrinters(connectionTypes: [ConnectionType.USB]);

    final sub = _printer.devicesStream.listen((list) {
      if (!completer.isCompleted && list.isNotEmpty) {
        completer.complete(
            list.where((p) => p.connectionType == ConnectionType.USB).toList());
      }
    });

    try {
      final printers =
          await completer.future.timeout(const Duration(seconds: 2));
      await sub.cancel();
      return printers;
    } catch (e) {
      await sub.cancel();
      return [];
    }
  }

  Future<bool> connectToFirstUsb() async {
    print('DEBUG: Iniciando autoconexión USB Directa...');
    try {
      // Si ya sabíamos qué impresora era, verificamos físicamente primero
      if (_lastVendorId != null) {
        final hardwareConnected = await checkHardwareConnection();
        if (!hardwareConnected) {
          print(
              'DEBUG: Impresora física desconectada. Purgando IDs guardados y forzando escaneo limpio.');
          _lastVendorId = null;
          _lastProductId = null;
        }
      }

      // Siempre purgar conexión fantasma antes de intentar reconectar
      if (_connectedPrinter != null) {
        try {
          await _printer.disconnect(_connectedPrinter!);
        } catch (_) {}
        _connectedPrinter = null;
      }

      final printers = await scanUsbPrinters();
      if (printers.isEmpty) {
        print('DEBUG: No se encontró hardware USB compatible en la librería');
        return false;
      }

      // Conectamos a la primera detectada por USB
      print('DEBUG: Enlazando con USB: ${printers.first.name}');
      final success = await connectToPrinter(printers.first);

      if (success) {
        // Guardamos las credenciales de hardware para verificarlas rápido la próxima vez
        _lastVendorId = int.tryParse(printers.first.vendorId ?? '');
        _lastProductId = int.tryParse(printers.first.productId ?? '');
      }

      return success;
    } catch (e) {
      print('DEBUG: Error de autoconexión: $e');
      return false;
    }
  }

  Future<bool> connectToPrinter(Printer printer) async {
    print(
        'DEBUG: Estableciendo enlace con ${printer.name} (${printer.address})...');
    try {
      await _printer.connect(printer);
      _connectedPrinter = printer;
      print('DEBUG: ¡Conectado!');
      return true;
    } catch (e) {
      print('DEBUG: Fallo de enlace: $e');
      _connectedPrinter = null;
      return false;
    }
  }

  bool get isConnected => _connectedPrinter?.isConnected == true;

  Future<bool> pingPrinter() async {
    return await checkHardwareConnection();
  }

  Future<bool> printFontAndQrTest() async {
    try {
      final hardwareConnected = await checkHardwareConnection();
      if (!hardwareConnected) return false;
      final connected = await connectToFirstUsb();
      if (!connected) return false;

      final bytes = <int>[];
      bytes.addAll([0x1B, 0x40]); // Init
      bytes.addAll([0x1B, 0x61, 0x01]); // Center

      bytes.addAll([0x1B, 0x45, 0x01]); // Bold
      bytes.addAll([0x1D, 0x21, 0x00]); // Normal
      bytes.addAll(_text('--- PRUEBA DE FUENTES ---\n\n'));

      bytes.addAll([0x1D, 0x21, 0x00]); // Normal
      bytes.addAll(_text('TAMANO NORMAL (0x00):\nCorredor Central Norte\n\n'));

      bytes.addAll([0x1D, 0x21, 0x01]); // Doble alto
      bytes.addAll(_text('DOBLE ALTO (0x01):\nCorredor Central Norte\n\n'));

      bytes.addAll([0x1D, 0x21, 0x10]); // Doble ancho
      bytes.addAll(_text('DOBLE ANCHO (0x10):\nCorredor Central Norte\n\n'));

      bytes.addAll([0x1D, 0x21, 0x11]); // Doble ancho y alto
      bytes.addAll(_text('GIGANTE (0x11):\nCorredor Central Norte\n\n'));

      bytes.addAll([0x1D, 0x21, 0x00]); // Normal
      bytes.addAll(_text('--- PRUEBA DE QR ---\n\n'));
      bytes.addAll([0x1B, 0x45, 0x00]); // No Bold

      bytes.addAll(_text('QR TAMANO 4 (0x04):\n'));
      bytes.addAll(
          [0x1D, 0x28, 0x6B, 0x04, 0x00, 0x31, 0x41, 0x32, 0x00]); // Model 2
      bytes.addAll([0x1D, 0x28, 0x6B, 0x03, 0x00, 0x31, 0x43, 0x04]); // Size 4
      bytes.addAll([0x1D, 0x28, 0x6B, 0x03, 0x00, 0x31, 0x45, 0x31]); // Lvl M
      final d4 = 'TEST-QR-SIZE-4'.codeUnits;
      bytes.addAll([
        0x1D,
        0x28,
        0x6B,
        (d4.length + 3) & 0xFF,
        ((d4.length + 3) >> 8) & 0xFF,
        0x31,
        0x50,
        0x30
      ]);
      bytes.addAll(d4);
      bytes.addAll([0x1D, 0x28, 0x6B, 0x03, 0x00, 0x31, 0x51, 0x30]); // Print
      bytes.addAll(_text('\n\n'));

      bytes.addAll(_text('QR TAMANO 5 (0x05):\n'));
      bytes.addAll([0x1D, 0x28, 0x6B, 0x04, 0x00, 0x31, 0x41, 0x32, 0x00]);
      bytes.addAll([0x1D, 0x28, 0x6B, 0x03, 0x00, 0x31, 0x43, 0x05]); // Size 5
      bytes.addAll([0x1D, 0x28, 0x6B, 0x03, 0x00, 0x31, 0x45, 0x31]);
      final d5 = 'TEST-QR-SIZE-5'.codeUnits;
      bytes.addAll([
        0x1D,
        0x28,
        0x6B,
        (d5.length + 3) & 0xFF,
        ((d5.length + 3) >> 8) & 0xFF,
        0x31,
        0x50,
        0x30
      ]);
      bytes.addAll(d5);
      bytes.addAll([0x1D, 0x28, 0x6B, 0x03, 0x00, 0x31, 0x51, 0x30]);
      bytes.addAll(_text('\n\n'));

      bytes.addAll(_text('QR TAMANO 6 (0x06):\n'));
      bytes.addAll([0x1D, 0x28, 0x6B, 0x04, 0x00, 0x31, 0x41, 0x32, 0x00]);
      bytes.addAll([0x1D, 0x28, 0x6B, 0x03, 0x00, 0x31, 0x43, 0x06]); // Size 6
      bytes.addAll([0x1D, 0x28, 0x6B, 0x03, 0x00, 0x31, 0x45, 0x31]);
      final d6 = 'TEST-QR-SIZE-6'.codeUnits;
      bytes.addAll([
        0x1D,
        0x28,
        0x6B,
        (d6.length + 3) & 0xFF,
        ((d6.length + 3) >> 8) & 0xFF,
        0x31,
        0x50,
        0x30
      ]);
      bytes.addAll(d6);
      bytes.addAll([0x1D, 0x28, 0x6B, 0x03, 0x00, 0x31, 0x51, 0x30]);
      bytes.addAll(_text('\n\n'));

      bytes.addAll([0x1B, 0x64, 0x04]);
      bytes.addAll([0x1D, 0x56, 0x42, 0x00]);

      if (_connectedPrinter == null) return false;
      await _printer.printData(_connectedPrinter!, Uint8List.fromList(bytes));
      return true;
    } catch (e) {
      return false;
    }
  }

  // ==================== Impresión x RAW Bytes ====================

  // bool?  → null significa permiso USB pendiente (solo Epson), true/false éxito/fallo
  Future<bool?> printTicket({
    required String transactionId,
    required double amount,
    required String qrData,
    required String cashierName,
    required String cashierCode,
    int? posLocationId,
    String? branchName,
    String? productName,
    bool isReprint = false,
    dynamic context,
  }) async {
    // Igual que hasta la 1.12.6: si falla, un reintento a los 500 ms
    final sw = Stopwatch()..start();
    bool? success = await _printTicketInternal(
      transactionId: transactionId,
      amount: amount,
      qrData: qrData,
      cashierName: cashierName,
      cashierCode: cashierCode,
      posLocationId: posLocationId,
      branchName: branchName,
      productName: productName,
      isReprint: isReprint,
      context: context,
    );
    if (success == false) {
      await Future.delayed(const Duration(milliseconds: 500));
      success = await _printTicketInternal(
        transactionId: transactionId,
        amount: amount,
        qrData: qrData,
        cashierName: cashierName,
        cashierCode: cashierCode,
        posLocationId: posLocationId,
        branchName: branchName,
        productName: productName,
        isReprint: isReprint,
        context: context,
      );
    }
    await PrintLogHelper.logPrintAttempt(
        transactionId, success, sw.elapsedMilliseconds,
        isReprint: isReprint);
    return success;
  }

  Future<bool?> _printTicketInternal({
    required String transactionId,
    required double amount,
    required String qrData,
    required String cashierName,
    required String cashierCode,
    int? posLocationId,
    String? branchName,
    String? productName,
    bool isReprint = false,
    dynamic context,
  }) async {
    print('DEBUG: Iniciando impresión de venta...');
    try {
      print('DEBUG: Generando bytes ESC/POS...');
      // Forzamos UTC-5 para Ecuador/Colombia
      final nowUtc = DateTime.now().toUtc();
      final now = nowUtc.subtract(const Duration(hours: 5));

      final dateStr =
          '${now.day.toString().padLeft(2, '0')}/${now.month.toString().padLeft(2, '0')}/${now.year}';
      final timeStr =
          '${now.hour.toString().padLeft(2, '0')}:${now.minute.toString().padLeft(2, '0')}:${now.second.toString().padLeft(2, '0')}';

      final bytes = <int>[];
      bytes.addAll([0x1B, 0x40]); // Init
      bytes.addAll([0x1B, 0x61, 0x00]); // Todo a la Izquierda
      bytes.addAll([0x1B, 0x45, 0x01]); // Bold
      bytes.addAll([0x1D, 0x21, 0x00]); // Tamaño NORMAL
      bytes.addAll(_text('Corredor Central Norte\n'));

      if (branchName != null && branchName.trim().isNotEmpty) {
        bytes.addAll(_text('Estacion: ${branchName.trim().toUpperCase()} \n'));
      }

      if (isReprint) {
        bytes.addAll(_text('*** REIMPRESIÓN ***\n'));
      }

      bytes.addAll([0x1B, 0x45, 0x00]); // Quitar bold
      bytes.addAll(_text('Fecha: $dateStr $timeStr\n'));
      if (!transactionId.endsWith(cashierCode)) {
        bytes.addAll(_text('Serial: $transactionId-$cashierCode\n'));
      } else {
        bytes.addAll(_text('Serial: $transactionId\n'));
      }

      bytes.addAll([0x1B, 0x61, 0x01]); // Centrar (denominación + QR)
      bytes.addAll([0x1B, 0x45, 0x01]); // Bold
      bytes.addAll([0x1D, 0x21, 0x31]); // Ancho x4 (igual), alto x2 (50% del alto anterior)

      bytes.addAll(_text('\$${CurrencyFormatter.format(amount)}\n'));

      bytes.addAll([0x1B, 0x45, 0x00]); // Quitar bold
      bytes.addAll([0x1D, 0x21, 0x00]); // Tamaño NORMAL

      // QR de la venta, centrado y más grande (+35% respecto al módulo 5 previo: módulo 7)
      bytes.addAll(_cmdQrCode(qrData, moduleSize: 5));

      bytes.addAll([0x1B, 0x61, 0x00]); // Volver a la izquierda
      bytes.addAll([0x1B, 0x64, 0x01]); // 1 salto
      bytes.addAll([0x1D, 0x56, 0x42, 0x00]); // Cortar papel

      final epson = await _isEpsonConnected();
      if (epson) {
        print('DEBUG: Enviando ticket vía USB Host API (Epson)...');
        return await _epsonService.printBytes(Uint8List.fromList(bytes));
      }

      // Ruta flutter_thermal_printer para otras impresoras
      final connected = await connectToFirstUsb();
      if (!connected) {
        print('DEBUG: No se pudo establecer conexión USB para el ticket');
        return false;
      }
      if (_connectedPrinter == null) return false;
      await _printer.printData(_connectedPrinter!, Uint8List.fromList(bytes));
      print('DEBUG: Impresión de ticket completada');
      return true;
    } catch (e) {
      print('DEBUG: Fallo en printTicket: $e');
      return false;
    }
  }

  /// Imprime ticket de Arqueo.
  Future<bool?> printArqueoTicket({
    required double totalAmount,
    required List<Map<String, dynamic>> products,
    required String cashierName,
    String? reviewerName,
    String? branchName,
    Map<String, dynamic>? daySummary,
  }) async {
    print('DEBUG: Iniciando impresión de ARQUEO...');
    try {
      final bytes = <int>[];
      bytes.addAll([0x1B, 0x40]); // Init
      bytes.addAll([0x1B, 0x61, 0x00]); // Izquierda para todo el tiquete
      bytes.addAll([0x1B, 0x45, 0x01]); // Bold
      bytes.addAll(_text('CORREDOR CENTRAL NORTE\n'));
      bytes.addAll([0x1D, 0x21, 0x11]); // Tamaño x2
      bytes.addAll(_text('ARQUEO DE CAJA\n'));
      bytes.addAll([0x1D, 0x21, 0x00]); // Normal
      bytes.addAll([0x1B, 0x45, 0x00]); // Quitar bold

      if (branchName != null && branchName.isNotEmpty) {
        bytes.addAll(_text('Estacion: $branchName\n\n'));
      }

      final now = DateTime.now();
      final dateStr =
          '${now.day.toString().padLeft(2, '0')}/${now.month.toString().padLeft(2, '0')}/${now.year}';
      final timeStr =
          '${now.hour.toString().padLeft(2, '0')}:${now.minute.toString().padLeft(2, '0')}';
      bytes.addAll(_text('Fecha Hora: $dateStr $timeStr\n\n'));

      // Detalle de productos
      for (var p in products) {
        final qty = p['qty'].toString();
        final name = p['name'].toString().toUpperCase();
        final total = CurrencyFormatter.format(p['total'] as double);
        bytes.addAll(_text('$qty x $name:$total\n'));
      }
      bytes.addAll(_text('\n'));

      bytes.addAll([0x1B, 0x45, 0x01]); // Bold
      bytes.addAll([0x1B, 0x61, 0x00]); // Izquierda
      bytes.addAll([0x1D, 0x21, 0x10]); // Doble ancho
      bytes.addAll(
          _text('SUBTOTAL: \$${CurrencyFormatter.format(totalAmount)}\n'));
      bytes.addAll(
          _text('FONDO: \$${CurrencyFormatter.format(_kFondoCaja)}\n'));
      bytes.addAll(_text(
          'TOTAL: \$${CurrencyFormatter.format(totalAmount + _kFondoCaja)}\n\n'));
      bytes.addAll([0x1D, 0x21, 0x00]); // Normal
      bytes.addAll([0x1B, 0x45, 0x00]); // Quitar bold

      bytes.addAll(_text('EFECTIVO:____________\n\n'));
      bytes.addAll(_text('SOBRANTE:__________\n'));
      bytes.addAll(_text('FALTANTE:___________\n\n\n'));

      bytes.addAll(_text('Fiscalizador:\n'));
      if (reviewerName != null && reviewerName.isNotEmpty) {
        bytes.addAll(_text('Nombre: $reviewerName\n'));
      } else {
        bytes.addAll(_text('Nombre:____________________\n'));
      }
      bytes.addAll(_text('Firma:_______________________\n\n\n'));

      bytes.addAll(_text('Cajero:\n'));
      bytes.addAll(_text('Nombre: $cashierName\n'));
      bytes.addAll(_text('Firma:_______________________\n\n\n\n'));

      if (daySummary != null) {
        bytes.addAll([0x1B, 0x61, 0x00]); // Left
        bytes.addAll([0x1B, 0x45, 0x01]); // Bold
        bytes.addAll(_text('RESUMEN DEL DIA\n'));
        bytes.addAll([0x1B, 0x45, 0x00]); // No Bold

        final tTrans = daySummary['totalTransactions'] ?? 0;
        bytes.addAll(_text('Transacciones Totales: $tTrans\n\n'));

        final List<String> dBreakdown = daySummary['breakdown'] ?? [];
        if (dBreakdown.isNotEmpty) {
          bytes.addAll([0x1B, 0x61, 0x00]); // Left
          for (final line in dBreakdown) {
            bytes.addAll(_text('$line\n'));
          }
          bytes.addAll(_text('\n'));
        }

        final double dTotal = daySummary['totalAmount'] ?? 0.0;
        bytes.addAll([0x1B, 0x45, 0x01]); // Bold
        bytes.addAll([0x1D, 0x21, 0x10]); // Doble ancho
        bytes.addAll(
            _text('SUBTOTAL: \$${CurrencyFormatter.format(dTotal)}\n'));
        bytes.addAll(
            _text('FONDO: \$${CurrencyFormatter.format(_kFondoCaja)}\n'));
        bytes.addAll(_text(
            'TOTAL: \$${CurrencyFormatter.format(dTotal + _kFondoCaja)}\n\n'));
        bytes.addAll([0x1D, 0x21, 0x00]); // Normal
        bytes.addAll([0x1B, 0x45, 0x00]); // Quitar bold
      }

      bytes.addAll([0x1B, 0x64, 0x01]); // 1 salto
      bytes.addAll([0x1D, 0x56, 0x42, 0x00]); // Cortar papel

      final epson = await _isEpsonConnected();
      if (epson) {
        return await _epsonService.printBytes(Uint8List.fromList(bytes));
      }

      final connected = await connectToFirstUsb();
      if (!connected) return false;
      if (_connectedPrinter == null) return false;
      await _printer.printData(_connectedPrinter!, Uint8List.fromList(bytes));
      return true;
    } catch (e) {
      print('DEBUG: Fallo en printArqueoTicket: $e');
      return false;
    }
  }

  /// Imprime ticket de cierre. Retorna null si se requiere permiso USB (Epson).
  Future<bool?> printClosingTicket({
    required String cashierName,
    required String cashierId,
    required String branchName,
    required int totalTransactions,
    required double totalAmount,
    required String startTime,
    required String endTime,
    int? posLocationId,
    String? qrData,
    List<String>? breakdown,
    int pmrCount = 0,
    List<String>? pmrHours,
    int reprintsCount = 0,
    dynamic cashList,
    double? cash,
    double? balance,
    Map<String, dynamic>? daySummary,
    dynamic context,
  }) async {
    bool? success = await _printClosingTicketInternal(
      cashierName: cashierName,
      cashierId: cashierId,
      branchName: branchName,
      totalTransactions: totalTransactions,
      totalAmount: totalAmount,
      startTime: startTime,
      endTime: endTime,
      posLocationId: posLocationId,
      qrData: qrData,
      breakdown: breakdown,
      pmrCount: pmrCount,
      pmrHours: pmrHours,
      reprintsCount: reprintsCount,
      cashList: cashList,
      cash: cash,
      balance: balance,
      context: context,
      daySummary: daySummary,
    );
    if (success == false) {
      print('DEBUG: Fallo primer intento de cierre, reintentando en 500ms...');
      await Future.delayed(const Duration(milliseconds: 500));
      success = await _printClosingTicketInternal(
        cashierName: cashierName,
        cashierId: cashierId,
        branchName: branchName,
        totalTransactions: totalTransactions,
        totalAmount: totalAmount,
        startTime: startTime,
        endTime: endTime,
        posLocationId: posLocationId,
        qrData: qrData,
        breakdown: breakdown,
        pmrCount: pmrCount,
        pmrHours: pmrHours,
        reprintsCount: reprintsCount,
        cashList: cashList,
        cash: cash,
        balance: balance,
        context: context,
        daySummary: daySummary,
      );
    }
    return success;
  }

  Future<bool?> _printClosingTicketInternal({
    required String cashierName,
    required String cashierId,
    required String branchName,
    required int totalTransactions,
    required double totalAmount,
    required String startTime,
    required String endTime,
    int? posLocationId,
    String? qrData,
    List<String>? breakdown,
    int pmrCount = 0,
    List<String>? pmrHours,
    int reprintsCount = 0,
    dynamic cashList,
    double? cash,
    double? balance,
    dynamic context,
    Map<String, dynamic>? daySummary,
  }) async {
    print('DEBUG: Iniciando impresión de CIERRE (Conexión forzada)...');
    try {
      final bytes = <int>[];
      bytes.addAll([0x1B, 0x40]); // Init
      bytes.addAll([0x1B, 0x61, 0x00]); // Left (Justificado a la izquierda)
      bytes.addAll([0x1B, 0x45, 0x01]); // Bold
      bytes.addAll([0x1D, 0x21, 0x11]); // Tamaño x2
      bytes.addAll(_text('CIERRE DE CAJA\n'));
      bytes.addAll([0x1D, 0x21, 0x00]); // Normal
      bytes.addAll([0x1B, 0x45, 0x00]);
      bytes.addAll(_text('Estacion: $branchName\n\n'));
      bytes.addAll([0x1B, 0x61, 0x00]); // Left
      bytes.addAll(_text('Cajero: $cashierName\n'));
      bytes.addAll(_text('Código: $cashierId - ${posLocationId ?? 0}\n'));
      bytes.addAll(_text('Cierre: $endTime\n\n'));

      if (breakdown != null && breakdown.isNotEmpty) {
        bytes.addAll([0x1B, 0x61, 0x00]); // Left
        bytes.addAll([0x1B, 0x45, 0x01]); // Bold
        bytes.addAll(_text('TARIFAS:\n'));
        bytes.addAll([0x1B, 0x45, 0x00]); // Normal
        for (var line in breakdown) {
          bytes.addAll(_text('$line\n'));
        }
        bytes.addAll(_text('\n'));
      }

      if (pmrCount > 0) {
        bytes.addAll([0x1B, 0x61, 0x00]); // Left
        bytes.addAll(_text('Aperturas PMR: $pmrCount\n'));
        if (pmrHours != null && pmrHours.isNotEmpty) {
          bytes.addAll(_text('Horas: ${pmrHours.join(", ")}\n'));
        }
        bytes.addAll(_text('\n'));
      }

      bytes.addAll([0x1B, 0x61, 0x00]); // Left
      bytes.addAll(_text('Transacciones: $totalTransactions\n'));
      bytes.addAll(_text('Reimpresiones: $reprintsCount\n\n'));

      bool isManualCash = false;
      double coinsTotal = 0.0;
      double billsTotal = 0.0;

      if (cashList is Map && cash != null) {
        coinsTotal = (cashList["coins_total"] as num?)?.toDouble() ?? 0.0;
        billsTotal = (cashList["bills_total"] as num?)?.toDouble() ?? 0.0;

        isManualCash = (coinsTotal == 0.0 && billsTotal == 0.0);
      }

      bytes.addAll([0x1B, 0x45, 0x01]); // Bold
      bytes.addAll([0x1B, 0x61, 0x00]); // Left
      bytes.addAll([0x1D, 0x21, 0x10]); // Doble ancho
      bytes.addAll(
          _text('SUBTOTAL: \$${CurrencyFormatter.format(totalAmount)}\n'));
      bytes.addAll(
          _text('FONDO: \$${CurrencyFormatter.format(_kFondoCaja)}\n'));
      bytes.addAll(_text(
          'TOTAL: \$${CurrencyFormatter.format(totalAmount + _kFondoCaja)}\n\n'));
      bytes.addAll([0x1D, 0x21, 0x00]); // Normal
      bytes.addAll([0x1B, 0x45, 0x00]); // Quitar bold

      if (cashList is Map && cash != null) {
        bytes.addAll([0x1B, 0x61, 0x00]); // Left

        if (isManualCash) {
          bytes.addAll([0x1B, 0x45, 0x01]); // Bold on
          bytes.addAll(_text('DIGITE EFECTIVO:\n\n'));
          bytes.addAll([0x1B, 0x45, 0x00]); // Bold off

          bytes.addAll(_text('Monedas: __________\n\n'));
          bytes.addAll(_text('Billetes: __________\n\n'));
          bytes.addAll(_text('Total: __________\n\n'));
        } else {
          bytes.addAll([0x1B, 0x45, 0x00]); // Bold off
          bytes.addAll(
              _text('Monedas: \$${CurrencyFormatter.format(coinsTotal)}\n'));
          bytes.addAll(
              _text('Billetes: \$${CurrencyFormatter.format(billsTotal)}\n'));

          bytes.addAll([0x1B, 0x45, 0x01]); // Bold on
          bytes.addAll([0x1D, 0x21, 0x10]); // x2 ancho
          bytes.addAll(
              _text('\nEFECTIVO: \$${CurrencyFormatter.format(cash)}\n\n'));
        }

        bytes.addAll([0x1B, 0x45, 0x00]); // Bold off
        bytes.addAll([0x1D, 0x21, 0x00]); // Normal size
      }

      if (qrData != null && qrData.isNotEmpty) {
        bytes.addAll(_text('\n'));
        bytes.addAll(_cmdQrCode(qrData));
        bytes.addAll(_text('\n\n'));
      }

      // 1. Cierre normal del taquillero (Sin arrastre)
      if (daySummary == null && !isManualCash && balance != null && balance.abs() >= 0.01) {
        if (balance < 0) {
          // Efectivo - Sistema = Negativo -> FALTANTE
          bytes.addAll([0x1B, 0x61, 0x00]); // Left
          bytes.addAll([0x1B, 0x45, 0x01]); // Bold
          bytes.addAll(_text(
              'FALTANTE: \$${CurrencyFormatter.format(balance.abs())}\n'));
          bytes.addAll([0x1B, 0x45, 0x00]); // No bold
          bytes.addAll(_text('\n\n'));
        }
        // No se imprime el sobrante en cierre normal.
      }

      if (daySummary != null) {
        bytes.addAll([0x1B, 0x61, 0x00]); // Left
        bytes.addAll([0x1B, 0x45, 0x01]); // Bold
        bytes.addAll(_text('RESUMEN DEL DIA\n'));
        bytes.addAll([0x1B, 0x45, 0x00]); // No Bold

        final tTrans = daySummary['totalTransactions'] ?? 0;
        bytes.addAll(_text('Transacciones Totales: $tTrans\n\n'));

        final List<String> dBreakdown = daySummary['breakdown'] ?? [];
        if (dBreakdown.isNotEmpty) {
          bytes.addAll([0x1B, 0x61, 0x00]); // Left
          for (final line in dBreakdown) {
            bytes.addAll(_text('$line\n'));
          }
          bytes.addAll(_text('\n'));
        }

        final double dTotal = daySummary['totalAmount'] ?? 0.0;
        final double totalArrastreFondo = dTotal + _kFondoCaja;

        bytes.addAll([0x1B, 0x45, 0x01]); // Bold
        bytes.addAll([0x1D, 0x21, 0x10]); // Doble ancho
        bytes.addAll(
            _text('SUBTOTAL: \$${CurrencyFormatter.format(dTotal)}\n'));
        bytes.addAll(
            _text('FONDO: \$${CurrencyFormatter.format(_kFondoCaja)}\n'));
        bytes.addAll(_text(
            'TOTAL: \$${CurrencyFormatter.format(totalArrastreFondo)}\n\n'));
        bytes.addAll([0x1D, 0x21, 0x00]); // Normal
        bytes.addAll([0x1B, 0x45, 0x00]); // Quitar bold

        // Solo se calcula sobrante/faltante cuando hay arrastre y si se digitó efectivo
        if (cash != null) {
          final double dBalance = cash - totalArrastreFondo;
          if (dBalance.abs() >= 0.01) {
            bytes.addAll([0x1B, 0x45, 0x01]); // Bold
            if (dBalance > 0) {
              bytes.addAll(_text(
                  'SOBRANTE: \$${CurrencyFormatter.format(dBalance)}\n'));
            } else {
              bytes.addAll(_text(
                  'FALTANTE: \$${CurrencyFormatter.format(dBalance.abs())}\n'));
            }
            bytes.addAll([0x1B, 0x45, 0x00]); // No bold
            bytes.addAll(_text('\n'));
          }
        }
      }

      bytes.addAll([
        0x1B,
        0x64,
        0x04
      ]); // Feed 4 lines para asegurar que salga del cabezal
      bytes.addAll([0x1D, 0x56, 0x42, 0x00]); // Cortar papel

      final epson = await _isEpsonConnected();
      if (epson) {
        print('DEBUG: Enviando cierre vía USB Host API (Epson)...');
        return await _epsonService.printBytes(Uint8List.fromList(bytes));
      }

      final connected = await connectToFirstUsb();
      if (!connected) {
        print('DEBUG: No se pudo establecer conexión USB para el cierre');
        return false;
      }
      if (_connectedPrinter == null) return false;
      await _printer.printData(_connectedPrinter!, Uint8List.fromList(bytes));
      print('DEBUG: Cierre impreso exitosamente');
      return true;
    } catch (e) {
      print('DEBUG: Error en printClosingTicket: $e');
      return false;
    }
  }

  // ==================== Utilidades UTF8 -> ASCII ====================

  List<int> _text(String text) {
    // Reemplazo simple para caracteres latinos
    return text
        .replaceAll('á', 'a')
        .replaceAll('é', 'e')
        .replaceAll('í', 'i')
        .replaceAll('ó', 'o')
        .replaceAll('ú', 'u')
        .replaceAll('ñ', 'n')
        .replaceAll('Á', 'A')
        .replaceAll('É', 'E')
        .replaceAll('Í', 'I')
        .replaceAll('Ó', 'O')
        .replaceAll('Ú', 'U')
        .replaceAll('Ñ', 'N')
        .codeUnits;
  }

  /// Genera comando nativo ESC/POS para QR Code (GS ( k)
  List<int> _cmdQrCode(String data, {int moduleSize = 5}) {
    final dataBytes = data.codeUnits;
    final store = dataBytes.length + 3;
    final bytes = <int>[];

    // 1. Modelo QR (Modelo 2)
    bytes.addAll([0x1D, 0x28, 0x6B, 0x04, 0x00, 0x31, 0x41, 0x32, 0x00]);
    // 2. Tamaño del módulo (por defecto 5; el tiquete de venta usa 8)
    bytes.addAll([0x1D, 0x28, 0x6B, 0x03, 0x00, 0x31, 0x43, moduleSize]);
    // 3. Nivel de corrección (M)
    bytes.addAll([0x1D, 0x28, 0x6B, 0x03, 0x00, 0x31, 0x45, 0x31]);
    // 4. Cargar datos
    final pL = store & 0xFF;
    final pH = (store >> 8) & 0xFF;
    bytes.addAll([0x1D, 0x28, 0x6B, pL, pH, 0x31, 0x50, 0x30]);
    bytes.addAll(dataBytes);
    // 5. Imprimir QR
    bytes.addAll([0x1D, 0x28, 0x6B, 0x03, 0x00, 0x31, 0x51, 0x30]);

    return bytes;
  }
}

final printerServiceProvider = Provider<PrinterService>((ref) {
  return PrinterService();
});
