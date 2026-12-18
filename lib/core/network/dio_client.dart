import 'dart:io';
import 'package:dio/dio.dart';
import 'package:dio/io.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../constants/api_constants.dart';
import '../storage/local_storage_repository.dart';
import 'dns_guard.dart';

// Proveedor global para inyectar el LocalStorageRepository en donde se necesite
final localStorageProvider = Provider<LocalStorageRepository>((ref) {
  return LocalStorageRepository();
});

// Proveedor global del cliente HTTP (Dio)
final dioProvider = Provider<Dio>((ref) {
  final storage = ref.read(localStorageProvider);
  
  final dio = Dio(BaseOptions(
    baseUrl: ApiConstants.baseUrl,
    connectTimeout: const Duration(seconds: 15),
    receiveTimeout: const Duration(seconds: 15),
    contentType: Headers.jsonContentType,
    responseType: ResponseType.json,
    headers: {
      'Accept': 'application/json',
    },
  ));

  // Bypass SSL for certificates that might not be trusted on port 8085
  dio.httpClientAdapter = IOHttpClientAdapter(
    createHttpClient: () {
      final client = HttpClient();
      client.badCertificateCallback = (X509Certificate cert, String host, int port) => true;
      return client;
    },
  );

  // Agregamos el interceptor para inyectar el token en cada petición
  dio.interceptors.add(AuthInterceptor(storage));
  
  return dio;
});

class AuthInterceptor extends Interceptor {
  final LocalStorageRepository _storage;

  AuthInterceptor(this._storage);

  @override
  void onRequest(RequestOptions options, RequestInterceptorHandler handler) async {
    final token = await _storage.getToken();
    if (token != null && token.isNotEmpty) {
      options.headers['Authorization'] = 'Bearer $token';
    }

    String? dynamicHost = await _storage.getHostUrl();
    if (dynamicHost != null && dynamicHost.isNotEmpty) {
      dynamicHost = dynamicHost.trim();
      if (!dynamicHost.endsWith('/api')) {
        if (dynamicHost.endsWith('/')) {
          dynamicHost = '${dynamicHost}api';
        } else {
          dynamicHost = '$dynamicHost/api';
        }
      }
      options.baseUrl = dynamicHost;
    }

    // DEBUG: Imprimir la petición completa resuelta por Dio
    print('DEBUG DIO REQ: [${options.method}] ${options.uri.toString()}');

    // Sin internet real las búsquedas DNS se cuelgan y se acumulan, ocupando los
    // hilos de E/S que también usan los archivos. Una sola búsqueda por servidor
    // a la vez: las peticiones simultáneas la comparten; si está colgada, fallan.
    try {
      await DnsGuard.resolve(options.uri.host);
    } catch (e) {
      print('DEBUG DIO DNS: ${options.uri.host} -> $e');
      handler.reject(
        DioException(
          requestOptions: options,
          type: DioExceptionType.connectionError,
          error: e,
          message: 'DNS no disponible',
        ),
        true,
      );
      return;
    }

    super.onRequest(options, handler);
  }

  @override
  void onError(DioException err, ErrorInterceptorHandler handler) {
    print('DEBUG DIO ERROR: [${err.requestOptions.method}] ${err.requestOptions.uri.toString()}');
    print('DEBUG DIO ERROR STATUS: ${err.response?.statusCode}');
    print('DEBUG DIO ERROR DATA: ${err.response?.data}');
    
    if (err.response?.statusCode == 401) {
      // TODO: Propagar evento para forzar Logout
    }
    super.onError(err, handler);
  }
}
