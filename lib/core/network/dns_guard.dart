import 'dart:async';
import 'dart:io';

/// Evita que se acumulen búsquedas DNS colgadas.
///
/// En Dart las búsquedas DNS (y también las escrituras de archivos) usan los
/// mismos hilos internos de E/S. Sin internet real (SIM suspendida con datos
/// encendidos) una búsqueda puede quedar colgada mucho tiempo, y el timeout de
/// Dio NO la cancela: el hilo sigue ocupado hasta que el sistema la vence.
///
/// Por eso se lleva un flag por servidor: mientras haya una búsqueda pendiente
/// para ese servidor, no se lanza otra (la petición se rechaza de inmediato).
/// El flag se apaga solo cuando la búsqueda termina de verdad, no cuando
/// vence la espera de la petición.
class DnsGuard {
  static final Map<String, Future<void>> _pending = {};

  /// Tiempo máximo que una petición espera al DNS (la búsqueda puede seguir)
  static const Duration maxWait = Duration(seconds: 3);

  static bool isPending(String host) => _pending.containsKey(host);

  /// Resuelve [host] o lanza [SocketException] si no se pudo en [maxWait] o
  /// si ya había una búsqueda pendiente para ese servidor.
  static Future<void> resolve(String host) async {
    if (host.isEmpty || InternetAddress.tryParse(host) != null) return;
    if (_pending.containsKey(host)) {
      throw SocketException('Búsqueda DNS anterior de $host aún pendiente');
    }

    final lookup = InternetAddress.lookup(host);
    // Flag activo hasta que la búsqueda termine (con éxito o error)
    _pending[host] = lookup
        .then((_) {}, onError: (_) {})
        .whenComplete(() => _pending.remove(host));

    try {
      await lookup.timeout(maxWait);
    } on TimeoutException {
      throw SocketException('DNS de $host sin respuesta en ${maxWait.inSeconds}s');
    }
  }
}
