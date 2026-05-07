package com.tafaseel.tafaseel_mobile

import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity: FlutterActivity() {
    private val pdfChannel = "tafaseel/pdf_native"
    private lateinit var pdfBridge: PdfNativeBridge

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        // Native PDF builder — composes A4 invoices/statements via
        // android.graphics.pdf.PdfDocument so we don't need dart_pdf
        // or the broken Print framework path.
        pdfBridge = PdfNativeBridge(applicationContext)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, pdfChannel)
            .setMethodCallHandler { call, result -> pdfBridge.handle(call, result) }
    }
}
