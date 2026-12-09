import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:ffmpeg_kit_flutter_new/ffmpeg_kit.dart';
import 'package:ffmpeg_kit_flutter_new/ffmpeg_kit_config.dart';
import 'package:ffmpeg_kit_flutter_new/ffprobe_kit.dart';
import 'package:ffmpeg_kit_flutter_new/return_code.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:path_provider/path_provider.dart';
import 'package:pdf/widgets.dart' as pw;
import 'package:permission_handler/permission_handler.dart';
import 'package:printing/printing.dart';
import 'package:share_plus/share_plus.dart';
import 'package:wakelock_plus/wakelock_plus.dart';

void main() => runApp(const App());

/// JPEG veya TIFF/RAW (CR2, NEF...) dosyasındaki EXIF yönünü (1-8) okur.
Future<int> exifOrientation(String path) async {
  RandomAccessFile? f;
  try {
    f = await File(path).open();
    final d = await f.read(131072);
    if (d.length < 12) return 1;
    int u16(int o, bool le) =>
        le ? d[o] | (d[o + 1] << 8) : (d[o] << 8) | d[o + 1];
    int u32(int o, bool le) => le
        ? d[o] | (d[o + 1] << 8) | (d[o + 2] << 16) | (d[o + 3] << 24)
        : (d[o] << 24) | (d[o + 1] << 16) | (d[o + 2] << 8) | d[o + 3];
    int fromTiff(int t) {
      if (t + 8 > d.length) return 1;
      final le = d[t] == 0x49;
      final ifd = t + u32(t + 4, le);
      if (ifd + 2 > d.length) return 1;
      final n = u16(ifd, le);
      for (var i = 0; i < n; i++) {
        final e = ifd + 2 + i * 12;
        if (e + 12 > d.length) break;
        if (u16(e, le) == 0x0112) {
          final v = u16(e + 8, le);
          return (v >= 1 && v <= 8) ? v : 1;
        }
      }
      return 1;
    }

    if ((d[0] == 0x49 && d[1] == 0x49) || (d[0] == 0x4D && d[1] == 0x4D)) {
      return fromTiff(0);
    }
    if (d[0] != 0xFF || d[1] != 0xD8) return 1;
    var pos = 2;
    while (pos + 4 <= d.length) {
      if (d[pos] != 0xFF) break;
      final m = d[pos + 1];
      if (m == 0xFF) {
        pos++;
        continue;
      }
      if (m == 0xD8 || m == 0x01 || (m >= 0xD0 && m <= 0xD7)) {
        pos += 2;
        continue;
      }
      if (m == 0xDA || m == 0xD9) break;
      final len = (d[pos + 2] << 8) | d[pos + 3];
      if (m == 0xE1 &&
          pos + 10 <= d.length &&
          d[pos + 4] == 0x45 &&
          d[pos + 5] == 0x78) {
        return fromTiff(pos + 10);
      }
      pos += 2 + len;
    }
  } catch (_) {
  } finally {
    try {
      await f?.close();
    } catch (_) {}
  }
  return 1;
}

String _orientFilter(int o) {
  switch (o) {
    case 2:
      return 'hflip';
    case 3:
      return 'transpose=2,transpose=2';
    case 4:
      return 'vflip';
    case 5:
      return 'transpose=0';
    case 6:
      return 'transpose=1';
    case 7:
      return 'transpose=3';
    case 8:
      return 'transpose=2';
  }
  return 'null';
}

class App extends StatelessWidget {
  const App({super.key});
  @override
  Widget build(BuildContext context) => MaterialApp(
        title: 'Nox',
        debugShowCheckedModeBanner: false,
        theme: ThemeData(colorSchemeSeed: Colors.indigo, useMaterial3: true),
        darkTheme: ThemeData(
            colorSchemeSeed: Colors.indigo,
            brightness: Brightness.dark,
            useMaterial3: true),
        home: const Home(),
      );
}

// ---------------------------------------------------------------------------
// Formatlar
// ---------------------------------------------------------------------------
const videoT = {'mp4', 'mkv', 'webm', 'avi', 'mov', 'flv', 'wmv', 'mpg', 'ts', 'gif'};
const audioT = {'mp3', 'wav', 'flac', 'ogg', 'opus', 'm4a', 'aac', 'wma', 'aiff'};
const imageT = {'png', 'jpg', 'webp', 'bmp', 'tiff', 'ico'};

const groups = <String, List<String>>{
  'Video': ['mp4', 'mkv', 'webm', 'avi', 'mov', 'flv', 'wmv', 'mpg', 'ts', 'gif'],
  'Ses': ['mp3', 'wav', 'flac', 'ogg', 'opus', 'm4a', 'aac', 'wma', 'aiff'],
  'Resim': ['png', 'jpg', 'webp', 'bmp', 'tiff', 'ico'],
  'Belge / diğer': ['pdf', 'txt', 'gz', 'hex', 'b64'],
};

const imageExts = ['png', 'jpg', 'jpeg', 'webp', 'bmp', 'gif', 'tif', 'tiff', 'ico'];
const rawExts = [
  'cr2', 'cr3', 'crw', 'nef', 'nrw', 'arw', 'dng', 'orf', 'rw2', 'raf', 'pef', 'srw',
];
const textExts = [
  'txt', 'md', 'csv', 'tsv', 'json', 'xml', 'html', 'htm', 'log', 'ini',
  'yaml', 'yml', 'srt', 'vtt', 'css', 'js', 'dart', 'py', 'java', 'c',
  'cpp', 'h', 'sql', 'sh', 'bat', 'conf', 'cfg',
];

// ---------------------------------------------------------------------------
// RAW (CR2/NEF/ARW/DNG...) gömülü JPEG önizleme çıkarıcı
// ---------------------------------------------------------------------------
int _rd(Uint8List b, int o, int n, bool le) {
  var v = 0;
  for (var i = 0; i < n; i++) {
    v = (v << 8) | b[le ? o + n - 1 - i : o + i];
  }
  return v;
}

Uint8List? _tiffPreview(Uint8List b) {
  if (b.length < 16) return null;
  final le = b[0] == 0x49;
  if (!le && b[0] != 0x4D) return null; // TIFF tabanlı değil (örn. CR3)
  final seen = <int>{};
  Uint8List? best;

  void cand(int? o, int? l) {
    if (o == null || l == null || l < 1000 || o + l > b.length) return;
    if (b[o] != 0xFF || b[o + 1] != 0xD8) return;
    if (b[o + 2] == 0xFF && b[o + 3] == 0xC4) return; // ham veri (lossless)
    if (best == null || l > best!.length) {
      best = Uint8List.sublistView(b, o, o + l);
    }
  }

  void ifd(int off) {
    if (off <= 0 || off + 2 > b.length || !seen.add(off)) return;
    final n = _rd(b, off, 2, le);
    int? jOff, jLen, sOff, sLen, comp;
    final subs = <int>[];
    for (var i = 0; i < n; i++) {
      final e = off + 2 + i * 12;
      if (e + 12 > b.length) break;
      final tag = _rd(b, e, 2, le);
      final type = _rd(b, e + 2, 2, le);
      final cnt = _rd(b, e + 4, 4, le);
      final val = _rd(b, e + 8, type == 3 ? 2 : 4, le);
      switch (tag) {
        case 0x103:
          comp = val;
        case 0x111:
          sOff = val;
        case 0x117:
          sLen = val;
        case 0x201:
          jOff = val;
        case 0x202:
          jLen = val;
        case 0x14A:
          if (cnt == 1) {
            subs.add(val);
          } else {
            final p = _rd(b, e + 8, 4, le);
            for (var k = 0; k < cnt; k++) {
              if (p + k * 4 + 4 <= b.length) subs.add(_rd(b, p + k * 4, 4, le));
            }
          }
      }
    }
    cand(jOff, jLen);
    if (comp == 6 || comp == 7) cand(sOff, sLen);
    for (final s in subs) {
      ifd(s);
    }
    final next = off + 2 + n * 12;
    if (next + 4 <= b.length) ifd(_rd(b, next, 4, le));
  }

  ifd(_rd(b, 4, 4, le));
  return best;
}

Uint8List? _scanJpeg(Uint8List b) {
  final starts = <int>[];
  for (var i = 0; i < b.length - 3; i++) {
    if (b[i] == 0xFF && b[i + 1] == 0xD8 && b[i + 2] == 0xFF && b[i + 3] != 0xC4) {
      starts.add(i);
    }
  }
  Uint8List? best;
  for (var k = 0; k < starts.length; k++) {
    final s = starts[k];
    final lim = k + 1 < starts.length ? starts[k + 1] : b.length;
    var e = -1;
    for (var i = lim - 2; i > s; i--) {
      if (b[i] == 0xFF && b[i + 1] == 0xD9) {
        e = i + 2;
        break;
      }
    }
    if (e > 0 && (best == null || e - s > best.length)) {
      best = Uint8List.sublistView(b, s, e);
    }
  }
  return best;
}

Future<String> extractRawJpeg(String path, String outDir) async {
  final b = await File(path).readAsBytes();
  final jpg = _tiffPreview(b) ?? _scanJpeg(b);
  if (jpg == null) throw 'Bu RAW dosyasında önizleme görüntüsü bulunamadı.';
  final out = '$outDir/_raw_preview.jpg';
  await File(out).writeAsBytes(jpg);
  return out;
}

// ---------------------------------------------------------------------------
// Yardımcılar
// ---------------------------------------------------------------------------
Future<String> uniquePath(String dir, String name) async {
  var path = '$dir/$name';
  if (!await File(path).exists()) return path;
  final dot = name.lastIndexOf('.');
  final b = dot > 0 ? name.substring(0, dot) : name;
  final e = dot > 0 ? name.substring(dot) : '';
  for (var i = 1;; i++) {
    path = '$dir/${b}_$i$e';
    if (!await File(path).exists()) return path;
  }
}

Future<String> moveTo(String src, String dir) async {
  await Directory(dir).create(recursive: true);
  final dest = await uniquePath(dir, src.split('/').last);
  await File(src).copy(dest);
  await File(src).delete();
  return dest;
}

String fmtSize(int b) {
  if (b < 1024) return '$b B';
  if (b < 1048576) return '${(b / 1024).toStringAsFixed(1)} KB';
  if (b < 1073741824) return '${(b / 1048576).toStringAsFixed(1)} MB';
  return '${(b / 1073741824).toStringAsFixed(2)} GB';
}

Future<void> gzipTo(Stream<List<int>> src, String out) async {
  final sink = File(out).openWrite();
  await src.transform(gzip.encoder).pipe(sink);
}

Future<void> base64To(Stream<List<int>> src, String out) async {
  final sink = File(out).openWrite();
  await src.transform(base64.encoder).transform(utf8.encoder).pipe(sink);
}

String fmtDur(Duration d) {
  String two(int n) => n.toString().padLeft(2, '0');
  final h = d.inHours;
  final m = d.inMinutes % 60;
  final s = d.inSeconds % 60;
  return h > 0 ? '$h:${two(m)}:${two(s)}' : '${two(m)}:${two(s)}';
}

String _hexLine(List<int> c, int o) {
  final hex = c.map((b) => b.toRadixString(16).padLeft(2, '0')).join(' ');
  final asc = String.fromCharCodes(c.map((b) => b >= 32 && b < 127 ? b : 46));
  return '${o.toRadixString(16).padLeft(8, '0')}  ${hex.padRight(47)}  |$asc|\n';
}

Future<void> hexDumpTo(Stream<List<int>> src, String out) async {
  final sink = File(out).openWrite();
  final buf = <int>[];
  var off = 0;
  await for (final chunk in src) {
    buf.addAll(chunk);
    var i = 0;
    final sb = StringBuffer();
    while (buf.length - i >= 16) {
      sb.write(_hexLine(buf.sublist(i, i + 16), off));
      off += 16;
      i += 16;
    }
    buf.removeRange(0, i);
    sink.write(sb.toString());
  }
  if (buf.isNotEmpty) sink.write(_hexLine(buf, off));
  await sink.close();
}

enum St { wait, run, done, err }

class Item {
  Item(this.path) {
    try {
      size = File(path).lengthSync();
    } catch (_) {}
  }
  final String path;
  int size = 0;
  St st = St.wait;
  String? msg;
  String? doneTarget;
  bool saved = false;
  List<String> outs = [];

  String get name => path.split('/').last;
  String get ext {
    final i = name.lastIndexOf('.');
    return i < 0 ? '' : name.substring(i + 1).toLowerCase();
  }

  String get base {
    final i = name.lastIndexOf('.');
    return i <= 0 ? name : name.substring(0, i);
  }
}

String outName(Item it, String t) {
  switch (t) {
    case 'gz':
      return '${it.name}.gz';
    case 'b64':
      return '${it.name}.b64.txt';
    case 'hex':
      return '${it.name}.hex.txt';
    default:
      return '${it.base}.$t';
  }
}

// ---------------------------------------------------------------------------
// Ekran
// ---------------------------------------------------------------------------
// ---------------------------------------------------------------------------
// İlerleme modeli, pencere ve logo
// ---------------------------------------------------------------------------
class Prog {
  const Prog({
    this.done = 0,
    this.total = 0,
    this.ok = 0,
    this.fail = 0,
    this.file = '',
    this.fileFrac,
    this.elapsed = Duration.zero,
  });
  final int done, total, ok, fail;
  final String file;
  final double? fileFrac;
  final Duration elapsed;

  double get overall => total == 0
      ? 0.0
      : ((done + (fileFrac ?? 0.0)) / total).clamp(0.0, 1.0).toDouble();

  Duration? get eta {
    final o = overall;
    if (o < 0.02 || elapsed.inSeconds < 3) return null;
    return Duration(seconds: (elapsed.inSeconds * (1 / o - 1)).round());
  }
}

class ProgressDialog extends StatelessWidget {
  const ProgressDialog({
    super.key,
    required this.prog,
    required this.onStop,
    required this.onHide,
  });
  final ValueNotifier<Prog> prog;
  final VoidCallback onStop, onHide;

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context).textTheme;
    return PopScope(
      canPop: false,
      child: ValueListenableBuilder<Prog>(
        valueListenable: prog,
        builder: (_, p, __) {
          final eta = p.eta;
          final cur = p.done >= p.total ? p.total : p.done + 1;
          return AlertDialog(
            title: const Text('Dönüştürülüyor'),
            content: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text('%${(p.overall * 100).round()}', style: t.headlineMedium),
                const SizedBox(height: 8),
                LinearProgressIndicator(value: p.overall, minHeight: 8),
                const SizedBox(height: 16),
                Text('Dosya $cur / ${p.total}', style: t.titleSmall),
                const SizedBox(height: 4),
                Text(p.file, maxLines: 2, overflow: TextOverflow.ellipsis),
                if (p.fileFrac != null) ...[
                  const SizedBox(height: 8),
                  LinearProgressIndicator(value: p.fileFrac),
                  const SizedBox(height: 2),
                  Text('Bu dosya: %${(p.fileFrac! * 100).round()}',
                      style: t.bodySmall),
                ],
                const SizedBox(height: 12),
                Text(
                    'Geçen: ${fmtDur(p.elapsed)}${eta != null ? '   •   Kalan ≈ ${fmtDur(eta)}' : ''}'),
                const SizedBox(height: 4),
                Text('Başarılı: ${p.ok}   Hata: ${p.fail}'),
              ],
            ),
            actions: [
              TextButton(
                  onPressed: onHide, child: const Text('Arka plana al')),
              FilledButton(onPressed: onStop, child: const Text('Durdur')),
            ],
          );
        },
      ),
    );
  }
}

class NoxLogo extends StatelessWidget {
  const NoxLogo({super.key, this.size = 28});
  final double size;
  @override
  Widget build(BuildContext context) => SizedBox(
        width: size,
        height: size,
        child: CustomPaint(painter: _NoxPainter()),
      );
}

class _NoxPainter extends CustomPainter {
  @override
  void paint(Canvas c, Size s) {
    final rect = Offset.zero & s;
    c.drawRRect(
      RRect.fromRectAndRadius(rect, Radius.circular(s.width * 0.22)),
      Paint()
        ..shader = const LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [Color(0xFF0B1020), Color(0xFF4F46E5)],
        ).createShader(rect),
    );
    double x(double v) => (((v - 512) * 1.3) + 512) / 1024 * s.width;
    double y(double v) => (((v - 512) * 1.3) + 512) / 1024 * s.height;
    final white = Paint()..color = Colors.white;
    c.drawRect(Rect.fromLTRB(x(300), y(270), x(392), y(754)), white);
    c.drawRect(Rect.fromLTRB(x(632), y(270), x(724), y(754)), white);
    final diag = Path()
      ..moveTo(x(300), y(270))
      ..lineTo(x(404), y(270))
      ..lineTo(x(724), y(754))
      ..lineTo(x(620), y(754))
      ..close();
    c.drawPath(
      diag,
      Paint()
        ..shader = const LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [Color(0xFF22D3EE), Color(0xFFA78BFA)],
        ).createShader(rect),
    );
  }

  @override
  bool shouldRepaint(covariant CustomPainter old) => false;
}

class Home extends StatefulWidget {
  const Home({super.key});
  @override
  State<Home> createState() => _HomeState();
}

class _HomeState extends State<Home> {
  final List<Item> items = [];
  String target = 'mp4';
  String? saveDir;
  bool busy = false;
  bool cancel = false;
  int total = 0;
  int doneCount = 0;
  String current = '';

  pw.Font? _font;
  bool _fontTried = false;

  // ---- ilerleme / bildirim durumu ----
  final prog = ValueNotifier<Prog>(const Prog());
  final waitMsg = ValueNotifier<String>('');
  final Stopwatch sw = Stopwatch();
  final Stopwatch waitSw = Stopwatch();
  int okCount = 0, failCount = 0;
  double? fileFrac;
  double? _durMs;
  int _lastPush = 0, _lastNotif = 0;
  bool dlgOpen = false, waitOpen = false;
  String waitBase = '';
  Timer? waitTimer;
  final FlutterLocalNotificationsPlugin _np = FlutterLocalNotificationsPlugin();
  bool _npTried = false, _npReady = false;

  @override
  void initState() {
    super.initState();
    try {
      FFmpegKitConfig.enableStatisticsCallback((stats) {
        final dm = _durMs;
        final num? t = stats.getTime();
        if (dm == null || t == null || dm <= 0) return;
        final f = t / dm;
        setFrac(f < 0 ? 0.0 : (f > 1 ? 1.0 : f));
      });
    } catch (_) {}
  }

  @override
  void dispose() {
    waitTimer?.cancel();
    prog.dispose();
    waitMsg.dispose();
    super.dispose();
  }

  void pushProg({bool force = false}) {
    final now = DateTime.now().millisecondsSinceEpoch;
    if (!force && now - _lastPush < 250) return;
    _lastPush = now;
    prog.value = Prog(
      done: doneCount,
      total: total,
      ok: okCount,
      fail: failCount,
      file: current,
      fileFrac: fileFrac,
      elapsed: sw.elapsed,
    );
    if (force || now - _lastNotif > 1000) {
      _lastNotif = now;
      notifUpdate(prog.value);
    }
  }

  void setFrac(double? f) {
    fileFrac = f;
    pushProg();
  }

  Stream<List<int>> counted(String path, int size) {
    var read = 0;
    return File(path).openRead().map((c) {
      read += c.length;
      if (size > 0) setFrac(read / size);
      return c;
    });
  }

  // ---- bildirim ----
  AndroidNotificationDetails _nd(int p, int max) => AndroidNotificationDetails(
        'nox_progress',
        'Dönüştürme ilerlemesi',
        channelDescription: 'Dönüştürme sürerken ilerlemeyi gösterir',
        importance: Importance.low,
        priority: Priority.low,
        showProgress: true,
        maxProgress: max,
        progress: p,
        onlyAlertOnce: true,
        ongoing: true,
        autoCancel: false,
      );

  Future<void> initNotif() async {
    if (_npTried) return;
    _npTried = true;
    try {
      await _np.initialize(const InitializationSettings(
          android: AndroidInitializationSettings('ic_notif')));
      await _np
          .resolvePlatformSpecificImplementation<
              AndroidFlutterLocalNotificationsPlugin>()
          ?.requestNotificationsPermission();
      _npReady = true;
    } catch (_) {}
  }

  Future<void> notifStart() async {
    if (!_npReady) return;
    try {
      await _np
          .resolvePlatformSpecificImplementation<
              AndroidFlutterLocalNotificationsPlugin>()
          ?.startForegroundService(
            1,
            'Nox • Dönüştürülüyor',
            'Başlıyor…',
            notificationDetails: _nd(0, 1000),
            foregroundServiceTypes: {
              AndroidServiceForegroundType.foregroundServiceTypeDataSync
            },
          );
    } catch (_) {}
  }

  void notifUpdate(Prog p) {
    if (!_npReady) return;
    try {
      _np
          .show(
            1,
            'Nox • ${p.done} / ${p.total}  (%${(p.overall * 100).round()})',
            p.file,
            NotificationDetails(
                android: _nd((p.overall * 1000).round(), 1000)),
          )
          .catchError((_) {});
    } catch (_) {}
  }

  Future<void> notifEnd(int ok, int fail, bool cancelled) async {
    if (!_npReady) return;
    try {
      await _np
          .resolvePlatformSpecificImplementation<
              AndroidFlutterLocalNotificationsPlugin>()
          ?.stopForegroundService();
      await _np.cancel(1);
      await _np.show(
        2,
        cancelled ? 'Nox • Durduruldu' : 'Nox • Bitti',
        '$ok dosya dönüştürüldü${fail > 0 ? ', $fail hata' : ''}',
        const NotificationDetails(
          android: AndroidNotificationDetails(
            'nox_done',
            'Tamamlandı',
            channelDescription: 'Dönüştürme bitince haber verir',
            importance: Importance.defaultImportance,
            priority: Priority.defaultPriority,
          ),
        ),
      );
    } catch (_) {}
  }

  // ---- pencereler ----
  void showProgress() {
    if (dlgOpen || !mounted) return;
    dlgOpen = true;
    showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (_) => ProgressDialog(
          prog: prog, onStop: stop, onHide: hideProgress),
    ).then((_) => dlgOpen = false);
  }

  void hideProgress() {
    if (!dlgOpen || !mounted) return;
    dlgOpen = false;
    Navigator.of(context, rootNavigator: true).pop();
  }

  void _updWait() {
    waitMsg.value = '$waitBase\nGeçen süre: ${fmtDur(waitSw.elapsed)}';
  }

  void showWait(String base) {
    if (!mounted) return;
    waitBase = base;
    if (!waitSw.isRunning) {
      waitSw
        ..reset()
        ..start();
    }
    _updWait();
    waitTimer?.cancel();
    waitTimer = Timer.periodic(const Duration(seconds: 1), (_) => _updWait());
    if (waitOpen) return;
    waitOpen = true;
    showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (_) => PopScope(
        canPop: false,
        child: AlertDialog(
          content: Row(children: [
            const SizedBox(
                width: 28,
                height: 28,
                child: CircularProgressIndicator(strokeWidth: 3)),
            const SizedBox(width: 20),
            Expanded(
              child: ValueListenableBuilder<String>(
                valueListenable: waitMsg,
                builder: (_, m, __) => Text(m),
              ),
            ),
          ]),
        ),
      ),
    );
  }

  void hideWait() {
    waitTimer?.cancel();
    waitTimer = null;
    waitSw.stop();
    if (!waitOpen || !mounted) return;
    waitOpen = false;
    Navigator.of(context, rootNavigator: true).pop();
  }

  int get pending =>
      items.where((i) => i.st != St.done || i.doneTarget != target).length;
  int get unsaved =>
      items.where((i) => i.st == St.done && !i.saved).length;

  void toast(String m) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(m)));
  }

  // ---- izin / klasör -------------------------------------------------------
  Future<void> ensureStorage() async {
    try {
      if (await Permission.manageExternalStorage.isGranted) return;
      toast('Klasörlere yazabilmek için "Tüm dosyalara erişim" iznini aç.');
      final s = await Permission.manageExternalStorage.request();
      if (!s.isGranted) await Permission.storage.request();
    } catch (_) {}
  }

  Future<Directory> workDir() async {
    final d = Directory(
        '${(await getApplicationDocumentsDirectory()).path}/cikti');
    if (!await d.exists()) await d.create(recursive: true);
    return d;
  }

  Future<void> pickSaveDir() async {
    await ensureStorage();
    final d = await FilePicker.platform.getDirectoryPath();
    if (d == null) return;
    try {
      final f = File('$d/.yazma_testi');
      await f.writeAsString('x');
      await f.delete();
      setState(() => saveDir = d);
    } catch (_) {
      toast('Bu klasöre yazılamıyor. "Tüm dosyalara erişim" iznini ver ya da başka klasör seç.');
    }
  }

  // ---- dosya ekleme --------------------------------------------------------
  void addPaths(Iterable<String> paths) {
    final have = items.map((e) => e.path).toSet();
    setState(() {
      for (final p in paths) {
        if (have.add(p)) items.add(Item(p));
      }
    });
  }

  Future<void> addFiles() async {
    final r = await FilePicker.platform.pickFiles(
      allowMultiple: true,
      withData: false,
      onFileLoading: (s) {
        if (s == FilePickerStatus.picking) {
          showWait(
              'Dosyalar uygulamaya hazırlanıyor…\nSayı çok ise birkaç dakika sürebilir.');
        } else {
          hideWait();
        }
      },
    );
    hideWait();
    if (r == null) return;
    addPaths(r.files.map((f) => f.path).whereType<String>());
    toast('${r.files.length} dosya eklendi');
  }

  Future<void> addFolder() async {
    await ensureStorage();
    final d = await FilePicker.platform.getDirectoryPath();
    if (d == null) return;
    final found = <String>[];
    showWait('Klasör taranıyor…');
    try {
      await for (final e
          in Directory(d).list(recursive: true, followLinks: false)) {
        if (e is File) {
          found.add(e.path);
          if (found.length % 50 == 0) {
            waitBase = 'Klasör taranıyor…\n${found.length} dosya bulundu';
            _updWait();
          }
        }
      }
    } catch (e) {
      toast('Klasör tam okunamadı: $e');
    }
    waitBase = '${found.length} dosya listeye ekleniyor…';
    _updWait();
    await Future<void>.delayed(const Duration(milliseconds: 50));
    addPaths(found);
    hideWait();
    toast('${found.length} dosya eklendi');
  }

  Future<void> clearAll() async {
    if (unsaved > 0) {
      final ok = await showDialog<bool>(
        context: context,
        builder: (c) => AlertDialog(
          title: const Text('Kaydedilmemiş dosyalar var'),
          content: const Text(
              'Listeyi temizlersen henüz kaydedilmemiş dönüştürülmüş dosyalar silinir.'),
          actions: [
            TextButton(
                onPressed: () => Navigator.pop(c, false),
                child: const Text('Vazgeç')),
            FilledButton(
                onPressed: () => Navigator.pop(c, true),
                child: const Text('Temizle')),
          ],
        ),
      );
      if (ok != true) return;
    }
    for (final it in items) {
      if (it.st == St.done && !it.saved) {
        for (final o in it.outs) {
          try {
            await File(o).delete();
          } catch (_) {}
        }
      }
    }
    setState(() => items.clear());
    try {
      await FilePicker.platform.clearTemporaryFiles();
    } catch (_) {}
  }

  // ---- dönüştürme ----------------------------------------------------------
  Future<void> runAll() async {
    final todo = items
        .where((i) => i.st != St.done || i.doneTarget != target)
        .toList();
    if (todo.isEmpty) return;
    if (saveDir != null) await ensureStorage();
    await initNotif();
    setState(() {
      busy = true;
      cancel = false;
      doneCount = 0;
      okCount = 0;
      failCount = 0;
      fileFrac = null;
      current = '';
      total = todo.length;
    });
    sw
      ..reset()
      ..start();
    pushProg(force: true);
    showProgress();
    await notifStart();
    await WakelockPlus.enable();
    final work = await workDir();
    final tmp = await getTemporaryDirectory();

    for (final it in todo) {
      if (cancel) break;
      setState(() {
        it.st = St.run;
        it.msg = null;
        it.saved = false;
        current = it.name;
      });
      fileFrac = null;
      pushProg(force: true);
      try {
        var outs = await convertOne(it, work.path, tmp.path);
        var saved = false;
        String? note;
        if (saveDir != null) {
          try {
            final moved = <String>[];
            for (final o in outs) {
              moved.add(await moveTo(o, saveDir!));
            }
            outs = moved;
            saved = true;
          } catch (e) {
            note = 'Klasöre yazılamadı, uygulama içinde duruyor: $e';
          }
        }
        setState(() {
          it.outs = outs;
          it.st = St.done;
          it.doneTarget = target;
          it.saved = saved;
          it.msg = note;
          okCount++;
        });
      } catch (e) {
        setState(() {
          if (cancel) {
            it.st = St.wait;
          } else {
            it.st = St.err;
            it.msg = '$e';
            failCount++;
          }
        });
      }
      setState(() => doneCount++);
      fileFrac = null;
      pushProg(force: true);
    }
    sw.stop();
    await WakelockPlus.disable();
    hideProgress();
    await notifEnd(okCount, failCount, cancel);
    setState(() {
      busy = false;
      current = '';
    });
    toast(cancel
        ? 'Durduruldu.'
        : 'Bitti: $okCount başarılı${failCount > 0 ? ', $failCount hata' : ''}.');
  }

  void stop() {
    cancel = true;
    FFmpegKit.cancel();
  }

  Future<List<String>> convertOne(Item it, String work, String tmp) async {
    final t = target;
    var src = it.path;
    var sx = it.ext;
    if (rawExts.contains(sx)) {
      src = await extractRawJpeg(src, tmp);
      sx = 'jpg';
    }
    final out = await uniquePath(work, outName(it, t));

    switch (t) {
      case 'gz':
        await gzipTo(counted(it.path, it.size), out);
        return [out];
      case 'hex':
        await hexDumpTo(counted(it.path, it.size), out);
        return [out];
      case 'b64':
        await base64To(counted(it.path, it.size), out);
        return [out];
      case 'txt':
        if (!textExts.contains(sx)) {
          throw 'TXT için metin dosyası gerekir. Diğer dosyalar için HEX seç.';
        }
        await File(src).copy(out);
        return [out];
      case 'pdf':
        await toPdf(src, sx, out, tmp);
        return [out];
    }

    if (sx == 'pdf') {
      if (!imageT.contains(t)) {
        throw 'PDF yalnızca resim formatlarına (PNG, JPG...) dönüştürülür.';
      }
      return pdfToImages(src, it.base, t, work, tmp);
    }
    if (rawExts.contains(it.ext) && t == 'jpg') {
      await File(src).copy(out); // kayıpsız, doğrudan önizleme
      return [out];
    }
    await ffmpeg(src, sx, out, t);
    return [out];
  }

  Future<void> ffmpeg(String src, String sx, String out, String t) async {
    // Fotoğraf yan çıkmasın: EXIF yönünü kendimiz okuyup uygularız.
    final ori = (imageExts.contains(sx) || rawExts.contains(sx))
        ? await exifOrientation(src)
        : 1;
    final a = <String>['-y'];
    if (ori > 1) a.add('-noautorotate');
    a.addAll(['-i', src]);
    final vf = <String>[];
    if (ori > 1) vf.add(_orientFilter(ori));
    if (audioT.contains(t)) {
      a.add('-vn');
    } else if (t == 'gif') {
      if (!imageExts.contains(sx)) {
        vf.add('fps=12,scale=480:-1:flags=lanczos');
      }
    } else if (imageT.contains(t)) {
      if (!imageExts.contains(sx)) a.addAll(['-frames:v', '1']);
      if (t == 'ico') {
        vf.add('scale=256:256:force_original_aspect_ratio=decrease');
      }
      if (t == 'jpg') a.addAll(['-q:v', '2']);
    }
    if (vf.isNotEmpty && !audioT.contains(t)) a.addAll(['-vf', vf.join(',')]);
    if (ori > 1) a.addAll(['-map_metadata', '-1']);
    a.add(out);
    _durMs = null;
    if (!imageExts.contains(sx)) {
      try {
        final ps = await FFprobeKit.getMediaInformation(src);
        final info = await ps.getMediaInformation();
        final d = double.tryParse(info?.getDuration() ?? '');
        if (d != null && d > 0) _durMs = d * 1000;
      } catch (_) {}
    }
    final session = await FFmpegKit.executeWithArguments(a);
    _durMs = null;
    final rc = await session.getReturnCode();
    if (!ReturnCode.isSuccess(rc)) {
      final logs = await session.getAllLogsAsString();
      final tail = (logs ?? '').trim().split('\n').reversed.take(3).toList().reversed;
      try {
        await File(out).delete();
      } catch (_) {}
      throw 'Bu dönüşüm desteklenmiyor olabilir.\n${tail.join('\n')}';
    }
  }

  Future<pw.Font?> getFont() async {
    if (!_fontTried) {
      _fontTried = true;
      try {
        _font = await PdfGoogleFonts.notoSansRegular();
      } catch (_) {}
    }
    return _font;
  }

  Future<void> toPdf(String src, String sx, String out, String tmp) async {
    final doc = pw.Document();
    if (imageExts.contains(sx)) {
      var img = src;
      if (!['png', 'jpg', 'jpeg'].contains(sx) ||
          await exifOrientation(src) > 1) {
        img = '$tmp/_img.png';
        await ffmpeg(src, sx, img, 'png');
      }
      final image = pw.MemoryImage(await File(img).readAsBytes());
      doc.addPage(pw.Page(
          build: (_) =>
              pw.Center(child: pw.Image(image, fit: pw.BoxFit.contain))));
    } else if (textExts.contains(sx)) {
      final text =
          utf8.decode(await File(src).readAsBytes(), allowMalformed: true);
      final font = await getFont();
      final lines = text.split('\n');
      final widgets = <pw.Widget>[];
      for (var i = 0; i < lines.length; i += 40) {
        final end = i + 40 > lines.length ? lines.length : i + 40;
        widgets.add(pw.Text(lines.sublist(i, end).join('\n'),
            style: pw.TextStyle(font: font, fontSize: 10)));
      }
      doc.addPage(pw.MultiPage(build: (_) => widgets));
    } else {
      throw 'PDF için resim veya metin dosyası gerekir. Diğer dosyalar için HEX seçebilirsin.';
    }
    await File(out).writeAsBytes(await doc.save());
  }

  Future<List<String>> pdfToImages(
      String src, String base, String t, String work, String tmp) async {
    final bytes = await File(src).readAsBytes();
    final outs = <String>[];
    var n = 0;
    await for (final page in Printing.raster(bytes, dpi: 150)) {
      n++;
      final png = await page.toPng();
      final out = await uniquePath(work, '${base}_$n.$t');
      if (t == 'png') {
        await File(out).writeAsBytes(png);
      } else {
        final tp = '$tmp/_page.png';
        await File(tp).writeAsBytes(png);
        await ffmpeg(tp, 'png', out, t);
      }
      outs.add(out);
    }
    if (outs.isEmpty) throw 'PDF sayfaları okunamadı.';
    return outs;
  }

  // ---- kaydetme ------------------------------------------------------------
  Future<void> saveAll() async {
    if (saveDir == null) await pickSaveDir();
    if (saveDir == null) return;
    var n = 0, fail = 0;
    for (final it in items) {
      if (it.st != St.done || it.saved) continue;
      try {
        final moved = <String>[];
        for (final o in it.outs) {
          moved.add(await moveTo(o, saveDir!));
        }
        setState(() {
          it.outs = moved;
          it.saved = true;
          it.msg = null;
        });
        n++;
      } catch (_) {
        fail++;
      }
    }
    toast(fail == 0
        ? '$n dosya kaydedildi.'
        : '$n kaydedildi, $fail dosya yazılamadı (izin ver ya da başka klasör seç).');
  }

  // ---- arayüz --------------------------------------------------------------
  Widget header() {
    final t = Theme.of(context).textTheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(children: [
          Expanded(
            child: FilledButton.icon(
              onPressed: busy ? null : addFiles,
              icon: const Icon(Icons.add),
              label: const Text('Dosya ekle'),
            ),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: FilledButton.tonalIcon(
              onPressed: busy ? null : addFolder,
              icon: const Icon(Icons.folder_open),
              label: const Text('Klasörden ekle'),
            ),
          ),
        ]),
        const SizedBox(height: 16),
        Text('Hedef format', style: t.titleSmall),
        for (final g in groups.entries) ...[
          const SizedBox(height: 8),
          Text(g.key, style: t.labelMedium),
          const SizedBox(height: 4),
          Wrap(
            spacing: 8,
            runSpacing: 0,
            children: [
              for (final f in g.value)
                ChoiceChip(
                  label: Text(f.toUpperCase()),
                  selected: target == f,
                  onSelected: busy ? null : (_) => setState(() => target = f),
                ),
            ],
          ),
        ],
        const SizedBox(height: 12),
        Card(
          child: ListTile(
            leading: const Icon(Icons.save),
            title: Text(saveDir ?? 'Kayıt klasörü seçilmedi',
                maxLines: 2, overflow: TextOverflow.ellipsis),
            subtitle: Text(saveDir == null
                ? 'Seçmezsen sonuçlar uygulama içinde tutulur; "Hepsini kaydet" ile sonra klasör seçebilirsin.'
                : 'Dönüştürülen dosyalar doğrudan buraya yazılır.'),
            trailing: saveDir == null
                ? null
                : IconButton(
                    icon: const Icon(Icons.close),
                    onPressed: busy ? null : () => setState(() => saveDir = null),
                  ),
            onTap: busy ? null : pickSaveDir,
          ),
        ),
        const SizedBox(height: 8),
        Text(
          items.isEmpty
              ? 'Henüz dosya yok. "Dosya ekle" ile yüzlerce dosyayı birden seçebilirsin.'
              : '${items.length} dosya',
          style: t.titleSmall,
        ),
      ],
    );
  }

  Widget tile(Item it) {
    Widget leading;
    switch (it.st) {
      case St.wait:
        leading = const Icon(Icons.schedule);
      case St.run:
        leading = const SizedBox(
            width: 24,
            height: 24,
            child: CircularProgressIndicator(strokeWidth: 2));
      case St.done:
        leading = const Icon(Icons.check_circle, color: Colors.green);
      case St.err:
        leading = const Icon(Icons.error, color: Colors.red);
    }
    String sub;
    if (it.st == St.err) {
      sub = it.msg ?? 'Hata';
    } else if (it.st == St.done) {
      final n = it.outs.length == 1
          ? it.outs.first.split('/').last
          : '${it.outs.length} dosya';
      sub = '$n${it.saved ? ' • kaydedildi' : ''}${it.msg != null ? '\n${it.msg}' : ''}';
    } else {
      sub = fmtSize(it.size);
    }
    Widget? trailing;
    if (it.st == St.done) {
      trailing = IconButton(
        icon: const Icon(Icons.share),
        onPressed: () => Share.shareXFiles(it.outs.map((o) => XFile(o)).toList()),
      );
    } else if (!busy) {
      trailing = IconButton(
        icon: const Icon(Icons.close),
        onPressed: () => setState(() => items.remove(it)),
      );
    }
    return ListTile(
      dense: true,
      contentPadding: EdgeInsets.zero,
      leading: leading,
      title: Text(it.name, maxLines: 1, overflow: TextOverflow.ellipsis),
      subtitle: Text(sub, maxLines: 3, overflow: TextOverflow.ellipsis),
      trailing: trailing,
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            const NoxLogo(size: 30),
            const SizedBox(width: 10),
            const Text('Nox',
                style: TextStyle(
                    fontWeight: FontWeight.w900, letterSpacing: 2)),
          ],
        ),
        actions: [
          IconButton(
            tooltip: 'Listeyi temizle',
            icon: const Icon(Icons.delete_sweep),
            onPressed: (busy || items.isEmpty) ? null : clearAll,
          ),
        ],
      ),
      body: ListView.builder(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
        itemCount: items.length + 1,
        itemBuilder: (_, i) => i == 0 ? header() : tile(items[i - 1]),
      ),
      bottomNavigationBar: SafeArea(
        child: Padding(
          padding: const EdgeInsets.all(12),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (busy) ...[
                ValueListenableBuilder<Prog>(
                  valueListenable: prog,
                  builder: (_, p, __) => InkWell(
                    onTap: showProgress,
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        LinearProgressIndicator(
                            value: p.total == 0 ? null : p.overall),
                        const SizedBox(height: 4),
                        Text(
                          '${p.done} / ${p.total}  •  %${(p.overall * 100).round()}  •  ${p.file}  (detay için dokun)',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ],
                    ),
                  ),
                ),
                const SizedBox(height: 8),
              ],
              Row(children: [
                Expanded(
                  child: busy
                      ? FilledButton.icon(
                          onPressed: stop,
                          icon: const Icon(Icons.stop),
                          label: const Text('Durdur'))
                      : FilledButton.icon(
                          onPressed: pending == 0 ? null : runAll,
                          icon: const Icon(Icons.transform),
                          label: Text('Dönüştür ($pending)')),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: OutlinedButton.icon(
                    onPressed: (busy || unsaved == 0) ? null : saveAll,
                    icon: const Icon(Icons.save_alt),
                    label: Text('Hepsini kaydet ($unsaved)'),
                  ),
                ),
              ]),
            ],
          ),
        ),
      ),
    );
  }
}
