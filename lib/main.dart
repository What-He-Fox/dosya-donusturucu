import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:ffmpeg_kit_flutter_new/ffmpeg_kit.dart';
import 'package:ffmpeg_kit_flutter_new/return_code.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:path_provider/path_provider.dart';
import 'package:pdf/widgets.dart' as pw;
import 'package:permission_handler/permission_handler.dart';
import 'package:printing/printing.dart';
import 'package:share_plus/share_plus.dart';
import 'package:wakelock_plus/wakelock_plus.dart';

void main() => runApp(const App());

class App extends StatelessWidget {
  const App({super.key});
  @override
  Widget build(BuildContext context) => MaterialApp(
        title: 'Dosya Dönüştürücü',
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

Future<void> gzipTo(String inp, String out) async {
  final sink = File(out).openWrite();
  await File(inp).openRead().transform(gzip.encoder).pipe(sink);
}

Future<void> base64To(String inp, String out) async {
  final sink = File(out).openWrite();
  await File(inp)
      .openRead()
      .transform(base64.encoder)
      .transform(utf8.encoder)
      .pipe(sink);
}

String _hexLine(List<int> c, int o) {
  final hex = c.map((b) => b.toRadixString(16).padLeft(2, '0')).join(' ');
  final asc = String.fromCharCodes(c.map((b) => b >= 32 && b < 127 ? b : 46));
  return '${o.toRadixString(16).padLeft(8, '0')}  ${hex.padRight(47)}  |$asc|\n';
}

Future<void> hexDumpTo(String inp, String out) async {
  final sink = File(out).openWrite();
  final buf = <int>[];
  var off = 0;
  await for (final chunk in File(inp).openRead()) {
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

