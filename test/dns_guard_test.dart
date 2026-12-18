import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:red_recarga_pos/core/network/dns_guard.dart';

void main() {
  final ok = [InternetAddress.loopbackIPv4];
  late int lookups;
  late Completer<List<InternetAddress>> completer;

  setUp(() {
    lookups = 0;
    completer = Completer();
    DnsGuard.lookup = (_) {
      lookups++;
      return completer.future;
    };
  });
  tearDown(() => DnsGuard.lookup = InternetAddress.lookup);

  test('peticiones simultáneas comparten la búsqueda y ambas pasan', () async {
    final saldo = DnsGuard.resolve('a.test');
    final tarifas = DnsGuard.resolve('a.test');
    completer.complete(ok);
    await Future.wait([saldo, tarifas]);
    expect(lookups, 1);
  });

  test('si el DNS falla, fallan todas y la siguiente vuelve a buscar', () async {
    final checks = [
      expectLater(DnsGuard.resolve('b.test'), throwsA(isA<SocketException>())),
      expectLater(DnsGuard.resolve('b.test'), throwsA(isA<SocketException>())),
    ];
    completer.completeError(const SocketException('fallo'));
    await Future.wait(checks);

    completer = Completer()..complete(ok);
    await DnsGuard.resolve('b.test');
    expect(lookups, 2);
  });

  test('búsqueda colgada: vence, no se acumulan y se recupera al terminar',
      () async {
    await expectLater(
        DnsGuard.resolve('c.test'), throwsA(isA<SocketException>()));

    final watch = Stopwatch()..start();
    for (var i = 0; i < 10; i++) {
      await expectLater(
          DnsGuard.resolve('c.test'), throwsA(isA<SocketException>()));
    }
    expect(watch.elapsed, lessThan(const Duration(seconds: 1)));
    expect(lookups, 1);

    completer.complete(ok);
    await pumpEventQueue();
    completer = Completer()..complete(ok);
    await DnsGuard.resolve('c.test');
    expect(lookups, 2);
  });
}
