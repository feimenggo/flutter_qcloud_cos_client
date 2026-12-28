import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:qcloud_cos_client/qcloud_cos_client.dart';

class _Adapter implements HttpClientAdapter {
  late FutureOr<ResponseBody> Function(RequestOptions) respond;
  final requests = <RequestOptions>[];

  @override
  Future<ResponseBody> fetch(RequestOptions options,
      Stream<Uint8List>? requestStream, Future<void>? cancelFuture) async {
    requests.add(options);
    return respond(options);
  }

  @override
  void close({bool force = false}) {}
}

ResponseBody _reply(String body,
    {int status = 200, String? range, int? length, bool chunked = false}) {
  return ResponseBody.fromString(body, status, headers: {
    'content-type': [
      status >= 400 ? 'application/xml' : 'application/octet-stream'
    ],
    if (!chunked) 'content-length': ['${length ?? utf8.encode(body).length}'],
    if (range != null) 'Content-Range': [range],
    'etag': ['"v1"'],
  });
}

void main() {
  late Directory directory;
  late File file;
  late _Adapter adapter;
  late CosClient client;
  final progress = <int>[];

  setUp(() {
    directory = Directory.systemTemp.createTempSync('cos-range-');
    file = File('${directory.path}/data.tmp');
    adapter = _Adapter();
    progress.clear();
    client = CosClient(
      CosConfig(secretId: 'test', secretKey: 'test', domain: 'test.invalid'),
      dio: Dio()..httpClientAdapter = adapter,
    );
  });
  tearDown(() => directory.deleteSync(recursive: true));

  Future<CosResponse<GetObjectFileResult>> download({
    String? range = 'bytes=3-',
    FileAccessMode mode = FileAccessMode.append,
    CancelToken? token,
    bool deleteOnError = false,
    File? target,
  }) =>
      client.getObjectFile(
        bucket: 'mock',
        objectKey: 'sync/1/2',
        saveFile: target ?? file,
        headers: {if (range != null) 'Range': range},
        deleteOnError: deleteOnError,
        fileAccessMode: mode,
        cancelToken: token,
        onReceiveProgress: (n, total) => progress.add(n),
      );

  test('首次下载允许 200，保留响应元数据', () async {
    adapter.respond = (_) => _reply('ABCDEF');
    final result = await download(range: 'bytes=0-');
    expect(file.readAsStringSync(), 'ABCDEF');
    expect(result.data!.eTag, '"v1"');
    expect(progress.last, 6);
  });

  test('未指定范围的普通下载仍覆盖旧文件', () async {
    file.writeAsStringSync('existing');
    adapter.respond = (_) => _reply('ABCDEF');
    await download(range: null, mode: FileAccessMode.write);
    expect(file.readAsStringSync(), 'ABCDEF');
  });

  test('完整响应已经自动解压时不使用压缩长度判断落盘大小', () async {
    adapter.respond = (_) =>
        _reply('ABCDEF', length: 26)..headers['content-encoding'] = ['gzip'];
    await download(range: 'bytes=0-');
    expect(file.readAsStringSync(), 'ABCDEF');
  });

  test('206 从断点追加，Range 不区分大小写并参与签名', () async {
    file.writeAsStringSync('ABC');
    adapter.respond = (_) => _reply('DEF', status: 206, range: 'bytes 3-5/6');
    await download();
    final req = adapter.requests.single;
    expect(req.headers['range'], 'bytes=3-');
    expect(req.headers['accept-encoding'], 'identity');
    expect(req.headers['Authorization'], contains('q-header-list=host;range'));
    expect(file.readAsStringSync(), 'ABCDEF');
    expect(progress, [3]);
  });

  for (final range in ['bytes=3-5', 'bytes=-3']) {
    test('单独下载 $range 到新文件', () async {
      adapter.respond = (_) => _reply('DEF', status: 206, range: 'bytes 3-5/6');
      await download(range: range, mode: FileAccessMode.write);
      expect(file.readAsStringSync(), 'DEF');
    });
  }

  final invalid = <String, ResponseBody Function()>{
    '忽略 Range 返回整包': () => _reply('ABCDEF'),
    '200 附带范围': () => _reply('DEF', range: 'bytes 3-5/6'),
    '缺少 Content-Range': () => _reply('DEF', status: 206),
    '格式错误': () => _reply('DEF', status: 206, range: 'bytes invalid'),
    '等长但起点错位': () => _reply('CDE', status: 206, range: 'bytes 2-4/6'),
    '终点提前': () => _reply('DE', status: 206, range: 'bytes 3-4/6'),
    '终点越界': () => _reply('DEF', status: 206, range: 'bytes 3-5/5'),
    '长度声明错误': () => _reply('DEF', status: 206, range: 'bytes 3-5/6', length: 4),
    '状态码不符合下载协议': () => _reply('', status: 204),
  };
  for (final entry in invalid.entries) {
    test('${entry.key}时拒绝写入并保留断点', () async {
      file.writeAsStringSync('ABC');
      final token = CancelToken();
      adapter.respond = (_) => entry.value();
      await expectLater(download(token: token, deleteOnError: true),
          throwsA(isA<CosDownloadRangeException>()));
      expect(file.readAsStringSync(), 'ABC');
      expect(progress, isEmpty);
      expect(token.isCancelled, isFalse);
    });
  }

  test('请求期间临时文件被移走时拒绝把后半段另存为完整文件', () async {
    file.writeAsStringSync('ABC');
    adapter.respond = (_) {
      file.renameSync('${file.path}.finished');
      return _reply('DEF', status: 206, range: 'bytes 3-5/6');
    };
    await expectLater(download(), throwsA(isA<CosDownloadRangeException>()));
    expect(file.existsSync(), isFalse);
    expect(progress, isEmpty);
  });

  test('本地断点发生变化时不继续追加', () async {
    file.writeAsStringSync('ABCD');
    adapter.respond = (_) => _reply('DEF', status: 206, range: 'bytes 3-5/6');
    await expectLater(download(), throwsA(isA<CosDownloadRangeException>()));
    expect(file.readAsStringSync(), 'ABCD');
  });

  test('分块传输的实际长度不足时拒绝上报成功', () async {
    file.writeAsStringSync('ABC');
    adapter.respond =
        (_) => _reply('DE', status: 206, range: 'bytes 3-5/6', chunked: true);
    await expectLater(download(), throwsA(isA<CosDownloadRangeException>()));
  });

  test('网络断开保留原始异常及已写入的字节，可继续下载', () async {
    const error =
        SocketException('connection aborted', osError: OSError('abort', 103));
    adapter.respond = (_) => ResponseBody(() async* {
          yield Uint8List.fromList('ABC'.codeUnits);
          throw error;
        }(), 200, headers: {
          'content-length': ['6']
        });
    await expectLater(
        download(range: 'bytes=0-'),
        throwsA(
            isA<DioException>().having((e) => e.error, 'socket', same(error))));
    expect(file.readAsStringSync(), 'ABC');
    adapter.respond = (_) => _reply('DEF', status: 206, range: 'bytes 3-5/6');
    await download();
    expect(file.readAsStringSync(), 'ABCDEF');
  });

  test('连接超时保留 DioException 类型', () async {
    adapter.respond = (o) => throw DioException.connectionTimeout(
        timeout: const Duration(seconds: 1), requestOptions: o);
    await expectLater(
        download(),
        throwsA(isA<DioException>().having(
            (e) => e.type, 'type', DioExceptionType.connectionTimeout)));
    expect(file.existsSync(), isFalse);
  });

  test('发起前取消不发送请求', () async {
    final token = CancelToken()..cancel('cancel');
    await expectLater(
        download(token: token),
        throwsA(isA<DioException>()
            .having((e) => e.type, 'type', DioExceptionType.cancel)));
    expect(adapter.requests, isEmpty);
  });

  test('下载中取消保留断点，其他并发请求不受影响', () async {
    final token = CancelToken();
    final body = StreamController<Uint8List>();
    final started = Completer<void>();
    final other = File('${file.path}.other');
    adapter.respond = (_) {
      if (!started.isCompleted) {
        started.complete();
        return ResponseBody(body.stream, 200);
      }
      return _reply('ABC');
    };
    final first = download(range: 'bytes=0-', token: token);
    final cancelled = expectLater(
        first,
        throwsA(isA<DioException>()
            .having((e) => e.type, 'type', DioExceptionType.cancel)));
    await started.future;
    body.add(Uint8List.fromList('ABC'.codeUnits));
    await download(target: other, range: 'bytes=0-');
    for (int i = 0; i < 100 && progress.length < 2; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    token.cancel('pause');
    await cancelled;
    await body.close();
    expect(file.readAsStringSync(), 'ABC');
    expect(other.readAsStringSync(), 'ABC');
  });

  for (final code in [403, 404, 416]) {
    test('COS $code 保留 HTTP 状态和错误码，不写入错误正文', () async {
      file.writeAsStringSync('ABC');
      adapter.respond = (_) => _reply(
          '<Error><Code>Test</Code><Message>test</Message></Error>',
          status: code);
      await expectLater(
          download(),
          throwsA(isA<CosServiceError>()
              .having((e) => e.statusCode, 'status', code)
              .having((e) => e.code, 'code', 'Test')));
      expect(file.readAsStringSync(), 'ABC');
    });
  }

  test('损坏的错误 XML 不掩盖 403', () async {
    adapter.respond = (_) => _reply('<Error><Message>bad', status: 403);
    await expectLater(
        download(),
        throwsA(
            isA<CosServiceError>().having((e) => e.statusCode, 'status', 403)));
  });

  test('文件和内存下载均传递并签入版本及响应参数', () async {
    adapter.respond = (_) => _reply('ABC');
    const mime = 'text/plain; charset=utf-8';
    const headers = {'response-content-type': mime, 'versionId': 'old'};
    const version = 'a+b/c&v=1#tag';
    await client.getObjectFile(
        bucket: 'mock',
        objectKey: 'file',
        saveFile: file,
        versionId: version,
        headers: headers);
    final result = await client.getObject(
        bucket: 'mock', objectKey: 'file', headers: headers);
    expect(result.data!.objectData, 'ABC'.codeUnits);
    expect(adapter.requests.first.uri.queryParameters['versionId'], version);
    expect(adapter.requests.last.uri.queryParameters['versionId'], 'old');
    for (final req in adapter.requests) {
      expect(req.uri.queryParameters['response-content-type'], mime);
      expect(req.headers.containsKey('versionId'), isFalse);
      expect(req.headers.containsKey('response-content-type'), isFalse);
      expect(req.headers['Authorization'],
          contains('q-url-param-list=response-content-type;versionid'));
    }
  });
}
