import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:ffmpeg_kit_flutter_new/ffmpeg_kit.dart';
import 'package:ffmpeg_kit_flutter_new/return_code.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:path_provider/path_provider.dart';
import 'package:pdf/widgets.dart' as pw;
import 'package:printing/printing.dart';
import 'package:share_plus/share_plus.dart';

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

const mediaTargets = [
  'mp4', 'mkv', 'webm', 'avi', 'mov', 'gif',
  'mp3', 'wav', 'flac', 'ogg', 'm4a', 'aac',
  'png', 'jpg', 'webp', 'bmp',
];
const allTargets = [...mediaTargets, 'pdf'];
const imageExts = ['png', 'jpg', 'jpeg', 'webp', 'bmp', 'gif', 'tif', 'tiff'];
const rawExts = [
  'cr2', 'cr3', 'crw', 'nef', 'nrw', 'arw', 'dng', 'orf', 'rw2', 'raf', 'pef', 'srw',
];

// ---- RAW (CR2/NEF/ARW/DNG...) gömülü JPEG önizleme çıkarıcı ----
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

class Home extends StatefulWidget {
  const Home({super.key});
  @override
  State<Home> createState() => _HomeState();
}

class _HomeState extends State<Home> {
  String? inputPath;
  String target = 'mp4';
  bool busy = false;
  String status = 'Bir dosya seç, hedef formatı belirle.';
  String? outputPath;
  String _srcPath = '';
  String _srcExt = '';

  String get inName => inputPath == null ? '' : inputPath!.split('/').last;
  String get inExt =>
      inputPath == null ? '' : inputPath!.split('.').last.toLowerCase();

  Future<void> pick() async {
    final r = await FilePicker.platform.pickFiles(withData: false);
    if (r == null || r.files.single.path == null) return;
    setState(() {
      inputPath = r.files.single.path;
      outputPath = null;
      status = 'Seçildi: $inName';
    });
  }

  Future<void> convert() async {
    if (inputPath == null) return;
    setState(() {
      busy = true;
      outputPath = null;
      status = 'Dönüştürülüyor… (büyük dosyalar zaman alabilir)';
    });
    try {
      final dir = await getTemporaryDirectory();
      final base = inName.contains('.')
          ? inName.substring(0, inName.lastIndexOf('.'))
          : inName;
      final out = '${dir.path}/$base.$target';
      if (File(out).existsSync()) File(out).deleteSync();

      _srcPath = inputPath!;
      _srcExt = inExt;
      if (rawExts.contains(inExt)) {
        _srcPath = await extractRawJpeg(inputPath!, dir.path);
        _srcExt = 'jpg';
      }

      if (target == 'pdf') {
        await toPdf(out);
      } else if (_srcExt == 'jpg' && rawExts.contains(inExt) && target == 'jpg') {
        await File(_srcPath).copy(out); // kayıpsız, doğrudan önizleme
      } else {
        await ffmpeg(_srcPath, out);
      }
      setState(() {
        outputPath = out;
        status = 'Bitti ✓ $base.$target';
      });
    } catch (e) {
      setState(() => status = 'Hata: $e');
    } finally {
      setState(() => busy = false);
    }
  }

  Future<void> ffmpeg(String input, String out) async {
    var extra = '';
    if (target == 'gif' && !imageExts.contains(_srcExt)) {
      extra = '-vf "fps=12,scale=480:-1:flags=lanczos"';
    }
    final session =
        await FFmpegKit.execute('-y -i "$input" $extra "$out"');
    final rc = await session.getReturnCode();
    if (!ReturnCode.isSuccess(rc)) {
      final logs = await session.getAllLogsAsString();
      final tail = (logs ?? '').split('\n').reversed.take(4).toList().reversed;
      throw 'Bu dönüşüm desteklenmiyor olabilir.\n${tail.join('\n')}';
    }
  }

  Future<void> toPdf(String out) async {
    final doc = pw.Document();
    if (imageExts.contains(_srcExt)) {
      var img = _srcPath;
      if (!['png', 'jpg', 'jpeg'].contains(_srcExt)) {
        final tmp = '${(await getTemporaryDirectory()).path}/_tmp.png';
        await ffmpeg(_srcPath, tmp);
        img = tmp;
      }
      final bytes = File(img).readAsBytesSync();
      doc.addPage(pw.Page(
          build: (_) => pw.Center(child: pw.Image(pw.MemoryImage(bytes)))));
    } else {
      final content = utf8.decode(await File(inputPath!).readAsBytes(),
          allowMalformed: true);
      pw.Font? font;
      try {
        font = await PdfGoogleFonts.notoSansRegular();
      } catch (_) {}
      doc.addPage(pw.MultiPage(
        build: (_) => [
          pw.Text(content, style: pw.TextStyle(font: font, fontSize: 11)),
        ],
      ));
    }
    await File(out).writeAsBytes(await doc.save());
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Dosya Dönüştürücü')),
      body: Padding(
        padding: const EdgeInsets.all(20),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            FilledButton.icon(
              onPressed: busy ? null : pick,
              icon: const Icon(Icons.folder_open),
              label: const Text('Dosya seç'),
            ),
            const SizedBox(height: 20),
            DropdownButtonFormField<String>(
              value: target,
              decoration: const InputDecoration(
                  labelText: 'Hedef format', border: OutlineInputBorder()),
              items: allTargets
                  .map((t) => DropdownMenuItem(
                      value: t, child: Text(t.toUpperCase())))
                  .toList(),
              onChanged: busy ? null : (v) => setState(() => target = v!),
            ),
            const SizedBox(height: 20),
            FilledButton.tonalIcon(
              onPressed: (busy || inputPath == null) ? null : convert,
              icon: const Icon(Icons.transform),
              label: const Text('Dönüştür'),
            ),
            const SizedBox(height: 24),
            if (busy) const LinearProgressIndicator(),
            const SizedBox(height: 12),
            Text(status, textAlign: TextAlign.center),
            const SizedBox(height: 12),
            if (outputPath != null)
              OutlinedButton.icon(
                onPressed: () =>
                    Share.shareXFiles([XFile(outputPath!)]),
                icon: const Icon(Icons.save_alt),
                label: const Text('Kaydet / Paylaş'),
              ),
          ],
        ),
      ),
    );
  }
}
