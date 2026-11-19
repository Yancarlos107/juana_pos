import 'dart:async';
import 'dart:io';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Log de impresiones en `Android/data/<app>/files/log_impresiones.txt`.
///
/// IMPORTANTE: ninguna escritura bloquea a quien registra. En Dart las
/// escrituras de archivos comparten hilos internos (IOService) con las
/// búsquedas DNS; con la SIM suspendida esas búsquedas quedan colgadas y una
/// escritura con `await` en el camino de venta dejaba la venta e impresión
/// esperando hasta que vencía el DNS. Por eso las líneas se encolan y se
/// escriben en segundo plano, en orden, con la hora del momento del evento.
class PrintLogHelper {
  static const String _counterKey = 'print_log_counter';

  // Si una línea tarda más que esto en escribirse se anota el retraso
  // (evidencia de que los hilos de E/S estaban ocupados)
  static const Duration _slowWrite = Duration(seconds: 2);

  static Future<void> _queue = Future.value();
  static File? _logFile;

  /// Encola una operación de log; retorna de inmediato
  static void _enqueue(Future<void> Function() op) {
    _queue = _queue.then((_) => op()).catchError((Object e) {
      print('Error escribiendo log: $e');
    });
  }

  /// Incrementa y retorna el nuevo contador
  static Future<int> _incrementCounter() async {
    final prefs = await SharedPreferences.getInstance();
    int current = prefs.getInt(_counterKey) ?? 0;
    current++;
    await prefs.setInt(_counterKey, current);
    return current;
  }

  /// Resetea el contador a 0
  static Future<void> _resetCounter() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt(_counterKey, 0);
  }

  /// Obtiene el archivo log en el almacenamiento externo para acceso público
  static Future<File> _getLogFile() async {
    if (_logFile != null) return _logFile!;
    Directory? dir;
    try {
      if (Platform.isAndroid) {
        // En Android usamos getExternalStorageDirectory que apunta a Android/data/app/files/
        // Esto NO requiere permisos extra y es visible al conectar por USB.
        dir = await getExternalStorageDirectory();
      }
    } catch (_) {}
    dir ??= await getApplicationDocumentsDirectory();

    _logFile = File('${dir.path}/log_impresiones.txt');
    return _logFile!;
  }

  static String _formatDate(DateTime dt) {
    return '${dt.year}-${dt.month.toString().padLeft(2, '0')}-${dt.day.toString().padLeft(2, '0')} ${dt.hour.toString().padLeft(2, '0')}:${dt.minute.toString().padLeft(2, '0')}:${dt.second.toString().padLeft(2, '0')}';
  }

  /// Escribe una línea con la hora del evento [at]
  static Future<void> _write(DateTime at, String text) async {
    final file = await _getLogFile();
    var line = '[${_formatDate(at)}] $text';
    final delay = DateTime.now().difference(at);
    if (delay > _slowWrite) {
      line += ' (escrito con ${delay.inSeconds}s de retraso)';
    }
    await file.writeAsString('$line\n', mode: FileMode.append);
  }

  static void _append(String text) {
    final at = DateTime.now();
    _enqueue(() => _write(at, text));
  }

  /// Registra una nueva venta
  static Future<void> logSale(int itemsCount) async {
    final at = DateTime.now();
    _enqueue(() async {
      final counter = await _incrementCounter();
      await _write(at, 'Vez: $counter - Cantidad de ventas: $itemsCount');
    });
  }

  /// Registra el cierre de caja y resetea el contador
  static Future<void> logClosure() async {
    final at = DateTime.now();
    _enqueue(() async {
      await _write(at, '-----CIERRE DE CAJA------');
      await _resetCounter();
    });
  }

  /// Registra la conexión/desconexión de la impresora
  static Future<void> logPrinterEvent(bool connected, DateTime at) async {
    _enqueue(() => _write(
        at,
        connected
            ? 'IMPRESORA CONECTADA (RC176)'
            : 'IMPRESORA DESCONECTADA (RC175)'));
  }

  /// Registra cada intento de impresión de tiquete con su duración y resultado
  static Future<void> logPrintAttempt(String serial, bool? success, int ms,
      {bool isReprint = false}) async {
    final result = success == true
        ? 'OK'
        : (success == null ? 'SIN PERMISO USB' : 'FALLO');
    _append(
        'IMPRESION${isReprint ? ' (REIMPRESION)' : ''} $serial: $result en $ms ms');
  }

  /// Registra el código de error devuelto por la impresión USB nativa
  static Future<void> logPrintError(String code, String message) async {
    _append('ERROR IMPRESORA [$code]: $message');
  }

  /// Registra los cambios de estado de la conexión al servidor
  static Future<void> logNetworkEvent(bool online, String detail) async {
    _append(online
        ? 'RED: CON INTERNET ($detail)'
        : 'RED: SIN INTERNET ($detail)');
  }

  /// Registra un fallo en la base de datos local SQLite
  static Future<void> logDbError(String errorMessage) async {
    _append('ERROR BD: Fallo al guardar en SQLite. Motivo: $errorMessage');
  }
}
