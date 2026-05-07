import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_pdfview/flutter_pdfview.dart';
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';

/// In-app PDF preview backed by `flutter_pdfview` (Android's native
/// `PdfRenderer` API — no dart-pdf, no WebView, no Print framework).
///
/// **The screen pushes immediately** with a `Future<Uint8List>` from
/// the caller. While the future is pending, a spinner + status text
/// is shown. This makes the print experience feel responsive: the
/// user sees a screen change the instant they tap "Print", instead
/// of staring at a blocking dialog while the fetch happens.
///
/// Once bytes arrive, `flutter_pdfview` renders the PDF directly
/// from memory (`pdfData:`) — no temp file write on the hot path.
/// A file is only written lazily when the user taps "Share" so
/// `share_plus` can hand it off to the system intent.
class PdfPreviewScreen extends StatefulWidget {
  final Future<Uint8List> bytesFuture;
  final String title;
  final String fileName;

  const PdfPreviewScreen({
    super.key,
    required this.bytesFuture,
    required this.title,
    required this.fileName,
  });

  @override
  State<PdfPreviewScreen> createState() => _PdfPreviewScreenState();
}

class _PdfPreviewScreenState extends State<PdfPreviewScreen> {
  Uint8List? _bytes;
  String? _error;
  int _currentPage = 0;
  int _totalPages = 0;
  bool _rendered = false;

  @override
  void initState() {
    super.initState();
    widget.bytesFuture.then(
      (bytes) {
        if (!mounted) return;
        setState(() => _bytes = bytes);
      },
      onError: (e) {
        if (!mounted) return;
        setState(() => _error = e.toString());
      },
    );
  }

  Future<void> _share() async {
    if (_bytes == null) return;
    try {
      // Lazy write: only when the user actually shares do we touch
      // disk. Keeps the preview path free of file I/O.
      final tmp = await getTemporaryDirectory();
      final file = File('${tmp.path}/${widget.fileName}');
      await file.writeAsBytes(_bytes!, flush: true);
      await Share.shareXFiles(
        [XFile(file.path, mimeType: 'application/pdf')],
        subject: widget.title, text: widget.title,
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: Text('فشل المشاركة: $e'),
        backgroundColor: Colors.red,
      ));
    }
  }

  @override
  Widget build(BuildContext context) {
    return Directionality(
      textDirection: TextDirection.rtl,
      child: Scaffold(
        appBar: AppBar(
          title: Text(widget.title, style: const TextStyle(fontSize: 16)),
          backgroundColor: const Color(0xFF1E3A6D),
          foregroundColor: Colors.white,
          actions: [
            if (_rendered && _totalPages > 0)
              Center(
                child: Padding(
                  padding: const EdgeInsetsDirectional.symmetric(
                      horizontal: 8),
                  child: Text(
                    '${_currentPage + 1} / $_totalPages',
                    style: const TextStyle(fontSize: 13),
                  ),
                ),
              ),
          ],
        ),
        body: _buildBody(),
        bottomNavigationBar: SafeArea(
          child: Container(
            padding: const EdgeInsets.fromLTRB(8, 6, 8, 6),
            color: Colors.grey.shade100,
            child: Row(
              children: [
                Expanded(
                  child: ElevatedButton.icon(
                    icon: const Icon(Icons.print, size: 18),
                    label: const Text('طباعة / مشاركة'),
                    style: ElevatedButton.styleFrom(
                      backgroundColor: const Color(0xFF1E3A6D),
                      foregroundColor: Colors.white,
                      padding: const EdgeInsets.symmetric(vertical: 14),
                    ),
                    onPressed: _bytes == null ? null : _share,
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: OutlinedButton.icon(
                    icon: const Icon(Icons.close, size: 18),
                    label: const Text('إغلاق'),
                    style: OutlinedButton.styleFrom(
                      side: const BorderSide(color: Color(0xFF1E3A6D)),
                      foregroundColor: const Color(0xFF1E3A6D),
                      padding: const EdgeInsets.symmetric(vertical: 14),
                    ),
                    onPressed: () => Navigator.of(context).pop(),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildBody() {
    if (_error != null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(Icons.error_outline, color: Colors.red, size: 48),
              const SizedBox(height: 12),
              Text(_error!, textAlign: TextAlign.center),
            ],
          ),
        ),
      );
    }
    if (_bytes == null) {
      return const Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            CircularProgressIndicator(),
            SizedBox(height: 16),
            Text('جاري التحميل...',
                style: TextStyle(color: Colors.black54)),
          ],
        ),
      );
    }
    return Stack(
      children: [
        PDFView(
          // pdfData renders directly from memory — no temp file I/O on
          // the hot path. flutter_pdfview's native side handles the
          // bytes-to-PdfRenderer plumbing internally.
          pdfData: _bytes!,
          enableSwipe: true,
          swipeHorizontal: false,
          autoSpacing: true,
          pageFling: true,
          pageSnap: true,
          fitPolicy: FitPolicy.WIDTH,
          backgroundColor: Colors.grey,
          onRender: (pages) {
            if (!mounted) return;
            setState(() {
              _totalPages = pages ?? 0;
              _rendered = true;
            });
          },
          onError: (e) {
            if (!mounted) return;
            setState(() => _error = 'تعذّر عرض الـ PDF: $e');
          },
          onPageError: (page, e) {
            if (!mounted) return;
            setState(() => _error = 'تعذّر عرض الصفحة $page: $e');
          },
          onPageChanged: (current, total) {
            if (!mounted) return;
            setState(() => _currentPage = current ?? 0);
          },
        ),
        if (!_rendered)
          const Center(child: CircularProgressIndicator()),
      ],
    );
  }
}
