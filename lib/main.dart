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
    final r = await FilePicker.platform
        .pickFiles(allowMultiple: true, withData: false);
    if (r == null) return;
    addPaths(r.files.map((f) => f.path).whereType<String>());
    toast('${r.files.length} dosya eklendi');
  }

  Future<void> addFolder() async {
    await ensureStorage();
    final d = await FilePicker.platform.getDirectoryPath();
    if (d == null) return;
    final found = <String>[];
    try {
      await for (final e
          in Directory(d).list(recursive: true, followLinks: false)) {
        if (e is File) found.add(e.path);
      }
    } catch (e) {
      toast('Klasör tam okunamadı: $e');
    }
    addPaths(found);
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
    setState(() {
      busy = true;
      cancel = false;
      doneCount = 0;
      total = todo.length;
    });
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
        });
      } catch (e) {
        setState(() {
          if (cancel) {
            it.st = St.wait;
          } else {
            it.st = St.err;
            it.msg = '$e';
          }
        });
      }
      setState(() => doneCount++);
    }
    await WakelockPlus.disable();
    setState(() {
      busy = false;
      current = '';
    });
    toast(cancel ? 'Durduruldu.' : 'Bitti.');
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
        await gzipTo(it.path, out);
        return [out];
      case 'hex':
        await hexDumpTo(it.path, out);
        return [out];
      case 'b64':
        await base64To(it.path, out);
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
    final a = <String>['-y', '-i', src];
    if (audioT.contains(t)) {
      a.add('-vn');
    } else if (t == 'gif') {
      if (!imageExts.contains(sx)) {
        a.addAll(['-vf', 'fps=12,scale=480:-1:flags=lanczos']);
      }
    } else if (imageT.contains(t)) {
      if (!imageExts.contains(sx)) a.addAll(['-frames:v', '1']);
      if (t == 'ico') {
        a.addAll(['-vf', 'scale=256:256:force_original_aspect_ratio=decrease']);
      }
      if (t == 'jpg') a.addAll(['-q:v', '2']);
    }
    a.add(out);
    final session = await FFmpegKit.executeWithArguments(a);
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
      if (!['png', 'jpg', 'jpeg'].contains(sx)) {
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
        title: const Text('Dosya Dönüştürücü'),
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
                LinearProgressIndicator(
                    value: total == 0 ? null : doneCount / total),
                const SizedBox(height: 4),
                Text('$doneCount / $total  •  $current',
                    maxLines: 1, overflow: TextOverflow.ellipsis),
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
