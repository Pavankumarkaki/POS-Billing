package com.deeptaai.restaurant_pos

import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine

class MainActivity : FlutterActivity() {
    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        SppPrintChannel(flutterEngine.dartExecutor.binaryMessenger)
        ReceiptGalleryChannel(flutterEngine.dartExecutor.binaryMessenger, applicationContext)
    }
}
