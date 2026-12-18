import 'dart:async';
import 'dart:io';

/// Evita que se acumulen búsquedas DNS colgadas.
///
/// En Dart las búsquedas DNS (y también las escrituras de archivos) usan los
/// mismos hilos internos de E/S. Sin internet real (SIM suspendida con datos
/// encendidos) una búsqueda puede quedar colgada mucho tiempo, y el timeout de
/// Dio NO la cancela: el hilo sigue ocupado hasta que el sistema la vence.
///
/// Por eso hay como máximo UNA búsqueda en curso por servidor:
///  - si otra petición llega mientras está en curso, espera ese MISMO resultado
///    (varias peticiones simultáneas son normales, p. ej. saldo y tarifas al
///    entrar al dashboard; no se deben rechazar);
///  - si la búsqueda ya lleva más de [maxWait] se considera colgada y las
///    peticiones nuevas fallan de inmediato, sin lanzar otra.
class DnsGuard {
  static final Map<String, _PendingLookup> _pending = {};

  /// Tiempo máximo que se espera una búsqueda, contado desde que se lanzó
  /// (la búsqueda puede seguir en segundo plano)
  static const Duration maxWait = Duration(seconds: 3);

  /// Función de búsqueda; solo se reemplaza en pruebas
  static Future<List<InternetAddress>> Function(String host) lookup =
      InternetAddress.lookup;

  /// Resuelve [host] o lanza [SocketException] si el DNS falla o no responde.
  static Future<void> resolve(String host) async {
    if (host.isEmpty || InternetAddress.tryParse(host) != null) return;

    var pending = _pending[host];
    if (pending == null) {
      pending = _PendingLookup(lookup(host));
      _pending[host] = pending;
      // Se libera solo cuando la búsqueda termina de verdad (éxito o error)
      pending.result
          .then((_) {}, onError: (_) {})
          .whenComplete(() => _pending.remove(host));
    }

    final remaining = maxWait - pending.elapsed.elapsed;
    if (remaining <= Duration.zero) {
      throw SocketException('Búsqueda DNS de $host colgada');
    }
    try {
      await pending.result.timeout(remaining);
    } on TimeoutException {
      throw SocketException('DNS de $host sin respuesta en ${maxWait.inSeconds}s');
    }
  }
}

class _PendingLookup {
  final Future<List<InternetAddress>> result;
  final Stopwatch elapsed = Stopwatch()..start();

  _PendingLookup(this.result);
}
