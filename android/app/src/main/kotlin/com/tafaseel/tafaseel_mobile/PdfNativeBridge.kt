package com.tafaseel.tafaseel_mobile

import android.content.Context
import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.graphics.RectF
import android.graphics.Typeface
import android.graphics.pdf.PdfDocument
import android.text.Layout
import android.text.StaticLayout
import android.text.TextPaint
import com.google.zxing.BarcodeFormat
import com.google.zxing.oned.Code128Writer
import io.flutter.plugin.common.MethodChannel
import org.json.JSONArray
import org.json.JSONObject
import java.io.ByteArrayOutputStream
import java.io.File

/**
 * Native PDF builder. Receives a JSON payload from Flutter (invoice or
 * statement data), composes an A4 PDF using Android's `PdfDocument` +
 * `Canvas` APIs, and returns the bytes back across the MethodChannel.
 *
 * Why this exists: every other path the user tried failed —
 *   - `dart_pdf` rejected by user
 *   - `printing.convertHtml` hangs on Samsung WebView (#1517)
 *   - server PDFs felt slow over network
 *
 * `PdfDocument` is part of the Android SDK (API 19+), uses the same
 * Canvas you'd draw any view with, and produces a real PDF in memory
 * without touching the Print framework. Arabic shaping is handled by
 * the platform's text rendering — TextPaint + RTL-aware drawing
 * matches what the user sees in any Android app.
 */
class PdfNativeBridge(private val context: Context) {

    // ── brand palette (defaults; overridden per-render by `settings.style`)
    // Values mirror DEFAULT_INVOICE_SETTINGS['style'] in database.py so a
    // fresh install (before /sync/snapshot) renders with the same colours
    // the web shows. `applySettingsPalette()` swaps these in/out at the
    // start of each render based on the JSON forwarded from Dart.
    private var BRAND      = Color.rgb(0x1E, 0x3A, 0x6D)
    private var BRAND_SOFT = Color.rgb(0xEE, 0xF3, 0xFA)
    private var LINE       = Color.rgb(0xC9, 0xD3, 0xE0)
    private var INK        = Color.rgb(0x1A, 0x1A, 0x1A)
    private var MUTED      = Color.rgb(0x6B, 0x72, 0x80)
    private var DEBIT      = Color.rgb(0xB9, 0x1C, 0x1C)
    private var CREDIT     = Color.rgb(0x04, 0x78, 0x57)
    private var RETURN_C   = Color.rgb(0xEA, 0x58, 0x0C)
    private var STRIPE     = Color.rgb(0xF8, 0xFA, 0xFC)
    private var BADGE_BG   = Color.rgb(0xE8, 0xEE, 0xF5)

    /** Parse `#RRGGBB`/`#RGB` (web format) into an int ARGB color, or
     *  return `default` when the input is empty/malformed. */
    private fun parseHex(hex: String?, default: Int): Int {
        if (hex.isNullOrBlank()) return default
        return try {
            val s = if (hex.startsWith("#")) hex else "#$hex"
            Color.parseColor(s)
        } catch (_: Throwable) { default }
    }

    /** Re-bind the colour fields from the JSON sent by Dart. Called once
     *  per render. Unknown keys leave their current default in place. */
    private fun applySettingsPalette(settings: JSONObject?) {
        val style = settings?.optJSONObject("style") ?: return
        BRAND      = parseHex(style.optString("color_brand"),      BRAND)
        BRAND_SOFT = parseHex(style.optString("color_brand_soft"), BRAND_SOFT)
        LINE       = parseHex(style.optString("color_line"),       LINE)
        INK        = parseHex(style.optString("color_ink"),        INK)
        MUTED      = parseHex(style.optString("color_muted"),      MUTED)
        STRIPE     = parseHex(style.optString("color_accent"),     STRIPE)
    }

    /** Tri-state visibility check for `settings.show.<key>` flags coming
     *  from the web's /invoice-settings + /statement-settings forms.
     *  When the key is missing entirely we fall through to `default` so
     *  legacy snapshots (without `show` block) still render every field.
     *  Empty `settings` object → everything visible. */
    private fun showFlag(settings: JSONObject?, key: String, default: Boolean = true): Boolean {
        val show = settings?.optJSONObject("show") ?: return default
        if (!show.has(key)) return default
        return show.optBoolean(key, default)
    }

    /** Read a label from `settings.labels.<key>`, falling back to the
     *  in-app Arabic default when missing/empty. Mirrors the web's
     *  `labels` dict on /invoice-settings and /statement-settings. */
    private fun label(settings: JSONObject?, key: String, default: String): String {
        val labels = settings?.optJSONObject("labels") ?: return default
        val s = labels.optString(key, "").trim()
        return if (s.isEmpty()) default else s
    }

    /** Read a numeric style knob (e.g. font-size in pt) from
     *  `settings.style.<key>`, returning `default` on missing/blank. The
     *  config stores numbers as strings ("26", "8.5") so we parse them. */
    private fun styleNum(settings: JSONObject?, key: String, default: Float): Float {
        val style = settings?.optJSONObject("style") ?: return default
        val v = style.optString(key, "").trim()
        if (v.isEmpty()) return default
        return v.toFloatOrNull() ?: default
    }

    /** Look up a table column's display label by `id` from
     *  `settings.columns.<listKey>[]`. The web stores per-column labels
     *  HERE (overriding the global `labels.*` dict) — the statement's
     *  "فاتورة" / "دفعة / مرتجع" headers are not in `labels.col_debit/credit`
     *  but in `columns.movements[id=debit].label` and likewise for credit.
     *  Returns `default` when the list is missing or no row matches. */
    private fun colLabel(
        settings: JSONObject?, listKey: String, id: String, default: String
    ): String {
        val cols = settings?.optJSONObject("columns")?.optJSONArray(listKey)
            ?: return default
        for (i in 0 until cols.length()) {
            val col = cols.optJSONObject(i) ?: continue
            if (col.optString("id") == id) {
                val lbl = col.optString("label", "").trim()
                return if (lbl.isEmpty()) default else lbl
            }
        }
        return default
    }

    /** Whether a column is `enabled` in `settings.columns.<listKey>[]`.
     *  Defaults to `true` so legacy snapshots without a column entry
     *  still render every column. */
    private fun colEnabled(
        settings: JSONObject?, listKey: String, id: String
    ): Boolean {
        val cols = settings?.optJSONObject("columns")?.optJSONArray(listKey)
            ?: return true
        for (i in 0 until cols.length()) {
            val col = cols.optJSONObject(i) ?: continue
            if (col.optString("id") == id) {
                return col.optBoolean("enabled", true)
            }
        }
        return true
    }

    // A4 in points (1pt = 1/72 inch). PdfDocument expects pixels at 72dpi.
    private val PAGE_W = 595
    private val PAGE_H = 842
    private val MARGIN_L = 40
    private val MARGIN_R = 40
    private val MARGIN_T = 36
    private val MARGIN_B = 36
    private val CONTENT_W get() = PAGE_W - MARGIN_L - MARGIN_R

    // Lazily-loaded Cairo font. We copy the asset out of the apk's
    // flutter_assets folder into the cache dir on first use, since
    // Typeface.createFromAsset wants a real File path.
    private var cairoRegular: Typeface? = null
    private var cairoBold: Typeface? = null
    // Lazily-loaded company logo (bundled at assets/images/logo.png).
    // Decoded once on first render; null when the asset is missing or
    // unreadable so the header gracefully degrades to text-only.
    private var logoBitmap: Bitmap? = null
    private var logoLoaded: Boolean = false

    fun handle(call: io.flutter.plugin.common.MethodCall, result: MethodChannel.Result) {
        try {
            when (call.method) {
                "buildInvoicePdf" -> {
                    val payload = JSONObject(call.argument<String>("payload") ?: "{}")
                    val bytes = buildInvoicePdf(payload)
                    result.success(bytes)
                }
                "buildStatementPdf" -> {
                    val payload = JSONObject(call.argument<String>("payload") ?: "{}")
                    val bytes = buildStatementPdf(payload)
                    result.success(bytes)
                }
                "buildSanadPdf" -> {
                    val payload = JSONObject(call.argument<String>("payload") ?: "{}")
                    val bytes = buildSanadPdf(payload)
                    result.success(bytes)
                }
                else -> result.notImplemented()
            }
        } catch (e: Throwable) {
            result.error("native_pdf_error",
                "${e.javaClass.simpleName}: ${e.message}", null)
        }
    }

    // ──────────────────────────────────────────────────────────────────
    // INVOICE
    // ──────────────────────────────────────────────────────────────────

    private fun buildInvoicePdf(p: JSONObject): ByteArray {
        ensureFonts()
        val settings = p.optJSONObject("settings")
        applySettingsPalette(settings)
        val doc = PdfDocument()
        val pageInfo = PdfDocument.PageInfo.Builder(PAGE_W, PAGE_H, 1).create()
        val page = doc.startPage(pageInfo)
        val c = page.canvas

        var pageInfoLocal = pageInfo
        var pageLocal = page
        var canvas = c
        var pageNum = 1

        var y = drawBrandStripe(canvas)
        y = drawCompanyHeader(canvas, p.optJSONObject("company"), settings, y)
        y = drawInvoiceInfoCard(
            canvas, p.optJSONObject("header"), p.optJSONObject("customer"),
            settings, y
        )

        // Items table with pagination. We keep the full info card on
        // page 1 only; on continuation pages we redraw a slim header
        // (brand stripe + tiny "تابع — فاتورة #X" line) so the user
        // doesn't lose context on which document they're reading.
        val lines = p.optJSONArray("lines") ?: JSONArray()
        val operCode = p.optJSONObject("header")?.optString("oper_code", "") ?: ""
        val isReturn = p.optBoolean("is_return", false)
        // Reserve room at the bottom for totals (~190pt worst case),
        // notes (~44pt if present), and end marker (~30pt). On rows
        // that don't have totals attached (continuation pages) we use
        // a smaller reserve so we don't waste rows.
        val notesText = p.optString("notes", "").trim()
        val notesH = if (notesText.isNotEmpty() && showFlag(settings, "notes", true)) 44f else 0f
        val totalsH = estimateTotalsHeight(p.optJSONObject("totals"), settings)
        val endMarkerH = 30f
        val finalReserve = totalsH + notesH + endMarkerH + 14f
        val midReserve = endMarkerH + 14f  // for "page X — تابع" footer + safety

        val rowH = 22f
        val anyDiscount = run {
            if (!showFlag(settings, "line_discount", true)) return@run false
            var any = false
            for (i in 0 until lines.length()) {
                if (lines.getJSONObject(i).optDouble("disc_value", 0.0) > 0.0) {
                    any = true; break
                }
            }
            any
        }
        // Mirror the web's `show.item_code_suffix` toggle. Default off
        // so the bare item name renders unless the user explicitly
        // ticks the box on /invoice-settings.
        val showCodeSuffix = showFlag(settings, "item_code_suffix", false)

        // Header row + first data block
        y = drawItemsTableHeader(canvas, settings, y, anyDiscount)

        var i = 0
        while (i < lines.length()) {
            // Decide if we need a page break BEFORE drawing this row.
            // Last row needs to know about finalReserve (totals fit on
            // same page); other rows need at least one more rowH plus
            // the smaller midReserve.
            val isLast = i == lines.length() - 1
            val reserve = if (isLast) finalReserve else midReserve
            if (y + rowH + reserve > PAGE_H - MARGIN_B) {
                // Close this page with a small "تابع" indicator and
                // start a new one.
                drawContinuationFooter(canvas, pageNum)
                doc.finishPage(pageLocal)
                pageNum++
                pageInfoLocal = PdfDocument.PageInfo
                    .Builder(PAGE_W, PAGE_H, pageNum).create()
                pageLocal = doc.startPage(pageInfoLocal)
                canvas = pageLocal.canvas
                y = drawBrandStripe(canvas)
                y = drawInvoiceContinuationBanner(canvas, operCode, isReturn, y)
                y = drawItemsTableHeader(canvas, settings, y, anyDiscount)
            }
            y = drawItemRow(canvas, lines.getJSONObject(i), i, anyDiscount, y,
                showCodeSuffix = showCodeSuffix)
            i++
        }
        y += 8f  // breathing room after table

        // Totals + notes — guaranteed to fit because the loop above
        // reserved the room. But if we somehow miscounted (e.g. a very
        // tall notes block), spill onto a new page.
        if (y + totalsH + notesH + endMarkerH > PAGE_H - MARGIN_B) {
            drawContinuationFooter(canvas, pageNum)
            doc.finishPage(pageLocal)
            pageNum++
            pageInfoLocal = PdfDocument.PageInfo
                .Builder(PAGE_W, PAGE_H, pageNum).create()
            pageLocal = doc.startPage(pageInfoLocal)
            canvas = pageLocal.canvas
            y = drawBrandStripe(canvas)
            y = drawInvoiceContinuationBanner(canvas, operCode, isReturn, y)
        }
        y = drawInvoiceTotals(canvas, p.optJSONObject("totals"), settings, y,
            isReturn = isReturn)
        if (notesText.isNotEmpty() && showFlag(settings, "notes", true)) {
            y = drawNotes(canvas, notesText, y)
        }
        // End marker — at the BOTTOM of the LAST page, but never above y.
        drawEndMarkerSafe(canvas, "نهاية الفاتورة", y)
        if (pageNum > 1) {
            drawPageNumberFooter(canvas, pageNum, hasMore = false)
        }

        doc.finishPage(pageLocal)
        val out = ByteArrayOutputStream()
        doc.writeTo(out)
        doc.close()
        return out.toByteArray()
    }

    /** Estimate vertical space needed for the totals card. Mirrors
     *  the row count logic of drawInvoiceTotals so we can decide
     *  page breaks without actually drawing. */
    private fun estimateTotalsHeight(totals: JSONObject?, settings: JSONObject?): Float {
        val rowH = 22f
        val emphasisH = 34f
        var rowCount = 0
        val itemCount = totals?.optInt("item_count", 0) ?: 0
        if (itemCount > 0 && showFlag(settings, "item_count", true)) rowCount++
        if (showFlag(settings, "total_qty", true)) rowCount++
        val gross = totals?.optDouble("gross", 0.0) ?: 0.0
        val discount = totals?.optDouble("discount", 0.0) ?: 0.0
        val linesDiscount = totals?.optDouble("lines_discount", 0.0) ?: 0.0
        val surcharge = totals?.optDouble("surcharge", 0.0) ?: 0.0
        val tax = totals?.optDouble("tax", 0.0) ?: 0.0
        if (gross > 0 && (discount > 0 || surcharge > 0 || tax > 0)
            && showFlag(settings, "oper_value", true)) rowCount++
        if (linesDiscount > 0 && showFlag(settings, "line_discount", true)) rowCount++
        if (discount > 0 && showFlag(settings, "disc_value", true)) rowCount++
        if (surcharge > 0 && showFlag(settings, "add_value", false)) rowCount++
        if (tax > 0 && showFlag(settings, "tax_value", false)) rowCount++
        val previous = totals?.optDouble("previous", Double.NaN) ?: Double.NaN
        val newBalance = totals?.optDouble("new_balance", Double.NaN) ?: Double.NaN
        val hasPrev = !previous.isNaN() && !newBalance.isNaN()
        if (hasPrev && showFlag(settings, "prev_balance", true)) rowCount++
        return rowCount * rowH + emphasisH + 14f
    }

    // ──────────────────────────────────────────────────────────────────
    // STATEMENT
    // ──────────────────────────────────────────────────────────────────

    private fun buildStatementPdf(p: JSONObject): ByteArray {
        ensureFonts()
        val settings = p.optJSONObject("settings")
        applySettingsPalette(settings)
        val doc = PdfDocument()
        val movements = p.optJSONArray("movements") ?: JSONArray()
        // Pagination: first 18 rows on page 1, then 22 per subsequent page.
        val rowsFirst = 18
        val rowsRest = 22
        var pageNum = 1
        var idx = 0
        var pageInfo = PdfDocument.PageInfo.Builder(PAGE_W, PAGE_H, pageNum).create()
        var page = doc.startPage(pageInfo)
        var c = page.canvas

        var y = drawBrandStripe(c)
        y = drawStatementHeader(c, p.optJSONObject("company"),
            p.optJSONObject("period"), settings, y)
        y = drawCustomerBanner(c, p.optJSONObject("customer"),
            p.optJSONObject("account"), settings, y)
        if (showFlag(settings, "kpi_strip", true)) {
            y = drawKpiStrip(c, p.optJSONObject("totals"), settings, y)
        }
        y = drawStatementTableHeader(c, settings, y)

        var running = p.optJSONObject("account")
            ?.optDouble("start_balance", 0.0) ?: 0.0

        val rowsThisPage = rowsFirst
        var rowsDrawnThisPage = 0
        while (idx < movements.length()) {
            if (rowsDrawnThisPage >= rowsThisPage ||
                y + 22 > PAGE_H - MARGIN_B) {
                // close current page, start next
                drawPageNumberFooter(c, pageNum, hasMore = true)
                doc.finishPage(page)
                pageNum++
                pageInfo = PdfDocument.PageInfo.Builder(PAGE_W, PAGE_H, pageNum).create()
                page = doc.startPage(pageInfo)
                c = page.canvas
                y = drawBrandStripe(c)
                y = drawStatementContinuation(c, p.optJSONObject("customer"), settings, y)
                y = drawStatementTableHeader(c, settings, y)
                rowsDrawnThisPage = 0
            }
            val mv = movements.getJSONObject(idx)
            val dr = mv.optDouble("debit", 0.0)
            val cr = mv.optDouble("credit", 0.0)
            running += dr - cr
            y = drawStatementRow(c, idx + 1, mv, running, y)
            idx++
            rowsDrawnThisPage++
        }

        // Statement footer — table totals row + closing summary chips
        // mirroring the web's `_statement_footer` block. We may need to
        // bleed onto a fresh page if the current one is nearly full.
        val totalsObj = p.optJSONObject("totals")
        val acct      = p.optJSONObject("account")
        val finalBal  = running                       // post-loop running balance
        val totalDeb  = totalsObj?.optDouble("debit",  0.0) ?: 0.0
        val totalCrd  = totalsObj?.optDouble("credit", 0.0) ?: 0.0
        val totalSales   = totalsObj?.optDouble("sales",   0.0) ?: 0.0
        val totalReturns = totalsObj?.optDouble("returns", 0.0) ?: 0.0
        val salesQty   = totalsObj?.optDouble("sales_qty",   0.0) ?: 0.0
        val returnsQty = totalsObj?.optDouble("returns_qty", 0.0) ?: 0.0

        val needFooterH = 28f /* totals row */ + 18f /* gap */ + 60f /* chips */
        if (y + needFooterH > PAGE_H - MARGIN_B) {
            drawPageNumberFooter(c, pageNum, hasMore = true)
            doc.finishPage(page)
            pageNum++
            pageInfo = PdfDocument.PageInfo.Builder(PAGE_W, PAGE_H, pageNum).create()
            page = doc.startPage(pageInfo)
            c = page.canvas
            y = drawBrandStripe(c)
            y = drawStatementContinuation(c, p.optJSONObject("customer"), settings, y)
        }

        y = drawStatementTotalsRow(c, totalDeb, totalCrd, finalBal, settings, y)
        // Qty summary (section 4 on web): "ملخّص الكميّات" with sales/
        // returns/net chips. Skipped when all qty values are zero.
        if (showFlag(settings, "type_summary", true)) {
            y = drawStatementQtySummary(c, salesQty, returnsQty, settings, y)
        }
        // Closing chips (section 5 on web): final balance + movement count.
        y = drawStatementClosingChips(c,
            finalBal = finalBal,
            movementCount = movements.length(),
            totalSales = totalSales,
            totalReturns = totalReturns,
            salesQty = salesQty,
            returnsQty = returnsQty,
            settings = settings,
            yIn = y)

        drawEndMarker(c, "نهاية الكشف")
        drawPageNumberFooter(c, pageNum, hasMore = false)

        doc.finishPage(page)
        val out = ByteArrayOutputStream()
        doc.writeTo(out)
        doc.close()
        return out.toByteArray()
    }

    // ──────────────────────────────────────────────────────────────────
    // SANAD QABD (cash collection voucher)
    //
    // Layout:
    //   1. Brand stripe + company header (shared with invoice)
    //   2. Title pill ("سند قبض")
    //   3. Big "استلمنا من السيد/السيدة" banner with customer name
    //   4. Amount card — large numeric + Arabic words
    //   5. Notes (optional)
    //   6. Signature row (المستلم / المسلم)
    //   7. End marker
    // ──────────────────────────────────────────────────────────────────

    private fun buildSanadPdf(p: JSONObject): ByteArray {
        ensureFonts()
        val settings = p.optJSONObject("settings")
        applySettingsPalette(settings)
        val doc = PdfDocument()
        val pageInfo = PdfDocument.PageInfo.Builder(PAGE_W, PAGE_H, 1).create()
        val page = doc.startPage(pageInfo)
        val c = page.canvas

        var y = drawBrandStripe(c)
        y = drawCompanyHeader(c, p.optJSONObject("company"), settings, y)

        y = drawSanadTitle(c, y) + 8f

        // Header info card (reuses invoice info card visual minus barcode/items).
        y = drawSanadInfoCard(c, p.optJSONObject("header"),
            p.optJSONObject("customer"), settings, y) + 14f

        // Amount card — the focal point of a sanad. Big number + words.
        val amount = p.optDouble("amount", 0.0)
        y = drawSanadAmountCard(c, amount, y) + 12f

        // Balance band (before → after) — only when caller passed both
        // values. Sanad qabd reduces what the customer owes, so the
        // visual conveys "كان عليه X → بقي عليه Y".
        if (p.has("balance_before") || p.has("balance_after")) {
            val balBefore = if (p.has("balance_before"))
                p.optDouble("balance_before", 0.0) else null
            val balAfter = if (p.has("balance_after"))
                p.optDouble("balance_after", 0.0) else null
            y = drawSanadBalanceRow(c, balBefore, balAfter, y) + 12f
        }

        // Notes (optional)
        val notes = p.optString("notes", "").trim()
        if (notes.isNotEmpty()) {
            y = drawNotes(c, notes, y) + 10f
        }

        // Signature row — gives the printed sanad something to sign on.
        drawSanadSignatures(c, y + 24f)

        drawEndMarker(c, "نهاية السند")

        doc.finishPage(page)
        val out = ByteArrayOutputStream()
        doc.writeTo(out)
        doc.close()
        return out.toByteArray()
    }

    /** Centered "سند قبض" pill — visual equivalent of the invoice
     *  doc-title pill but full-width banner since a sanad has no items
     *  table competing for header space. */
    private fun drawSanadTitle(c: Canvas, yIn: Float): Float {
        val left = MARGIN_L.toFloat()
        val right = (MARGIN_L + CONTENT_W).toFloat()
        val h = 32f
        val rect = RectF(left, yIn, right, yIn + h)
        c.drawRoundRect(rect, 8f, 8f, paint(BRAND).apply {
            style = Paint.Style.FILL
        })
        drawCenteredText(c, "سند قبض", left + CONTENT_W / 2f,
            yIn + 22f, 16f, Color.WHITE, bold = true)
        return yIn + h
    }

    /** Smaller info card listing receipt no., date, customer name + code.
     *  Single column, three rows — mirrors the invoice info card visually
     *  but without the barcode/type-pill on the left half. */
    private fun drawSanadInfoCard(
        c: Canvas, header: JSONObject?, customer: JSONObject?,
        settings: JSONObject?, yIn: Float
    ): Float {
        val left = MARGIN_L.toFloat()
        val right = (MARGIN_L + CONTENT_W).toFloat()
        val cardH = 64f
        val rect = RectF(left, yIn, right, yIn + cardH)
        c.drawRoundRect(rect, 6f, 6f, paint(STRIPE).apply {
            style = Paint.Style.FILL
        })
        c.drawRoundRect(rect, 6f, 6f, paint(LINE).apply {
            style = Paint.Style.STROKE; strokeWidth = 0.6f
        })

        val pad = 12f
        val rRight = right - pad
        var ty = yIn + pad + 12f
        val custName = customer?.optString("name", "") ?: ""
        if (custName.isNotEmpty()) {
            drawRtlText(c, "اسم العميل : ", rRight, ty, 11f, MUTED,
                value = custName, valueSize = 13f, valueColor = INK,
                valueBold = true)
            ty += 16f
        }
        val operCode = header?.optString("oper_code", "") ?: ""
        val dateIso = header?.optString("date_iso", "") ?: ""
        val pieces = mutableListOf<String>()
        if (operCode.isNotEmpty() && operCode != "— محلّيّة —") {
            pieces.add("رقم السند : $operCode")
        }
        if (dateIso.isNotEmpty()) {
            pieces.add("التاريخ : $dateIso")
        }
        val custCode = customer?.optString("code", "") ?: ""
        if (custCode.isNotEmpty() && custCode != "0") {
            pieces.add("كود العميل : $custCode")
        }
        if (pieces.isNotEmpty()) {
            drawTextRTL(c, pieces.joinToString("    "), rRight, ty, 10f, INK)
        }
        return yIn + cardH
    }

    /** Large amount band — "المبلغ" label + big number + Arabic words.
     *  This is the visual centerpiece of the sanad. */
    private fun drawSanadAmountCard(
        c: Canvas, amount: Double, yIn: Float
    ): Float {
        val left = MARGIN_L.toFloat()
        val right = (MARGIN_L + CONTENT_W).toFloat()
        val h = 90f
        val rect = RectF(left, yIn, right, yIn + h)

        // Soft brand-tinted background with stronger border.
        c.drawRoundRect(rect, 10f, 10f, paint(STRIPE).apply {
            style = Paint.Style.FILL
        })
        c.drawRoundRect(rect, 10f, 10f, paint(BRAND).apply {
            style = Paint.Style.STROKE; strokeWidth = 1.5f
        })

        val pad = 14f
        val cx = left + CONTENT_W / 2f
        // "المبلغ" label
        drawCenteredText(c, "المبلغ", cx, yIn + pad + 10f, 11f, MUTED)
        // Big numeric value, formatted to 2 decimals with thousands separator.
        val numStr = String.format("%,.2f", amount) + " جنيه"
        drawCenteredText(c, numStr, cx, yIn + pad + 38f, 24f, BRAND, bold = true)
        // Arabic words representation — best-effort; long values are still
        // legible.
        val words = amountToArabicWords(amount)
        drawCenteredText(c, "فقط $words لا غير", cx,
            yIn + pad + 64f, 11f, INK)
        return yIn + h
    }

    /** Two-column band: balance BEFORE → balance AFTER. Each column
     *  shows the absolute value with a "عليه/له/مسدد" suffix in the
     *  semantic color (red/green/grey). The arrow between them makes
     *  the direction of change explicit. */
    private fun drawSanadBalanceRow(
        c: Canvas, before: Double?, after: Double?, yIn: Float
    ): Float {
        val left = MARGIN_L.toFloat()
        val right = (MARGIN_L + CONTENT_W).toFloat()
        val h = 56f
        val rect = RectF(left, yIn, right, yIn + h)
        c.drawRoundRect(rect, 8f, 8f, paint(Color.parseColor("#F8FAFC"))
            .apply { style = Paint.Style.FILL })
        c.drawRoundRect(rect, 8f, 8f, paint(LINE).apply {
            style = Paint.Style.STROKE; strokeWidth = 0.6f
        })

        val midX = left + CONTENT_W / 2f
        val arrowW = 24f
        val colW = (CONTENT_W - arrowW) / 2f - 8f

        // RIGHT column = "الرصيد قبل القبض" (RTL — right reads first)
        if (before != null) {
            val cxR = right - colW / 2f - 6f
            drawSanadBalanceCol(c, "الرصيد قبل القبض", before,
                cxR, yIn + 18f)
        }
        // Arrow
        drawCenteredText(c, "←", midX, yIn + 32f, 18f, MUTED, bold = true)
        // LEFT column = "الرصيد بعد القبض"
        if (after != null) {
            val cxL = left + colW / 2f + 6f
            drawSanadBalanceCol(c, "الرصيد بعد القبض", after,
                cxL, yIn + 18f)
        }
        return yIn + h
    }

    /** Helper for drawSanadBalanceRow — one labelled balance with
     *  numeric value + Arabic semantic suffix in the semantic color. */
    private fun drawSanadBalanceCol(
        c: Canvas, label: String, value: Double, cx: Float, yLabel: Float
    ) {
        drawCenteredText(c, label, cx, yLabel, 9.5f, MUTED)
        val suffix = when {
            value > 0 -> "عليه"
            value < 0 -> "له"
            else -> "مسدد"
        }
        val color = when {
            value > 0 -> RETURN_C
            value < 0 -> Color.parseColor("#15803D")  // green-700
            else -> MUTED
        }
        val numStr = if (value == 0.0) "0" else String.format("%.2f", kotlin.math.abs(value))
        drawCenteredText(c, "$numStr  $suffix",
            cx, yLabel + 18f, 13f, color, bold = true)
    }

    /** Two signature lines at the bottom — receiver and payer. */
    private fun drawSanadSignatures(c: Canvas, yIn: Float) {
        val left = MARGIN_L.toFloat()
        val right = (MARGIN_L + CONTENT_W).toFloat()
        val midX = left + CONTENT_W / 2f
        val sigW = 130f
        val gap = 30f
        val y = yIn + 14f
        val linePaint = paint(LINE).apply {
            style = Paint.Style.STROKE; strokeWidth = 0.8f
        }
        // Right column ("المستلم")
        val r1 = midX + gap / 2f
        c.drawLine(r1, y, r1 + sigW, y, linePaint)
        drawCenteredText(c, "توقيع المستلم", r1 + sigW / 2f,
            y + 14f, 10.5f, MUTED)
        // Left column ("المسلم")
        val l1 = midX - gap / 2f - sigW
        c.drawLine(l1, y, l1 + sigW, y, linePaint)
        drawCenteredText(c, "توقيع المسلم", l1 + sigW / 2f,
            y + 14f, 10.5f, MUTED)
    }

    /** Convert a decimal number to its Arabic-words representation, e.g.
     *  1250.50 → "ألف ومئتان وخمسون جنيهاً وخمسون قرشاً". Best-effort —
     *  covers values up to 999,999,999.99. Not exhaustive but the common
     *  range for a sanad qabd is well under that. */
    private fun amountToArabicWords(value: Double): String {
        if (value <= 0) return "صفر"
        val whole = value.toLong()
        val piasters = ((value - whole) * 100).toLong().coerceIn(0, 99)
        val sb = StringBuilder()
        if (whole > 0) sb.append(intToArabicWords(whole)).append(" جنيهاً")
        if (piasters > 0) {
            if (sb.isNotEmpty()) sb.append(" و")
            sb.append(intToArabicWords(piasters)).append(" قرشاً")
        }
        return sb.toString()
    }

    private fun intToArabicWords(n: Long): String {
        if (n == 0L) return "صفر"
        if (n < 0) return "سالب " + intToArabicWords(-n)

        val ones = arrayOf("", "واحد", "اثنان", "ثلاثة", "أربعة",
            "خمسة", "ستة", "سبعة", "ثمانية", "تسعة")
        val tens = arrayOf("", "عشرة", "عشرون", "ثلاثون", "أربعون",
            "خمسون", "ستون", "سبعون", "ثمانون", "تسعون")
        val teens = arrayOf("عشرة", "أحد عشر", "اثنا عشر", "ثلاثة عشر",
            "أربعة عشر", "خمسة عشر", "ستة عشر", "سبعة عشر",
            "ثمانية عشر", "تسعة عشر")
        val hundreds = arrayOf("", "مائة", "مئتان", "ثلاثمائة",
            "أربعمائة", "خمسمائة", "ستمائة", "سبعمائة",
            "ثمانمائة", "تسعمائة")

        if (n < 10) return ones[n.toInt()]
        if (n < 20) return teens[(n - 10).toInt()]
        if (n < 100) {
            val t = (n / 10).toInt()
            val o = (n % 10).toInt()
            return if (o == 0) tens[t] else "${ones[o]} و${tens[t]}"
        }
        if (n < 1000) {
            val h = (n / 100).toInt()
            val rest = n % 100
            return if (rest == 0L) hundreds[h]
                   else "${hundreds[h]} و${intToArabicWords(rest)}"
        }
        if (n < 1_000_000) {
            val k = n / 1000
            val rest = n % 1000
            val kPart = when (k) {
                1L -> "ألف"
                2L -> "ألفان"
                in 3..10 -> "${intToArabicWords(k)} آلاف"
                else -> "${intToArabicWords(k)} ألف"
            }
            return if (rest == 0L) kPart
                   else "$kPart و${intToArabicWords(rest)}"
        }
        // millions+ — same pattern
        val m = n / 1_000_000
        val rest = n % 1_000_000
        val mPart = when (m) {
            1L -> "مليون"
            2L -> "مليونان"
            in 3..10 -> "${intToArabicWords(m)} ملايين"
            else -> "${intToArabicWords(m)} مليون"
        }
        return if (rest == 0L) mPart
               else "$mPart و${intToArabicWords(rest)}"
    }

    /** Movement-table totals row — full-width band drawn directly under
     *  the last data row. Mirrors the web's `<tfoot>` styling: same column
     *  widths as the data table, brand-soft background, bold values. */
    private fun drawStatementTotalsRow(
        c: Canvas, totalDebit: Double, totalCredit: Double,
        finalBalance: Double, settings: JSONObject?, yIn: Float
    ): Float {
        val left = MARGIN_L.toFloat()
        val totalW = CONTENT_W.toFloat()
        val rowH = 26f
        c.drawRect(RectF(left, yIn, left + totalW, yIn + rowH),
            paint(STRIPE).apply { style = Paint.Style.FILL })
        c.drawRect(RectF(left, yIn, left + totalW, yIn + rowH),
            paint(BRAND).apply { style = Paint.Style.STROKE; strokeWidth = 0.6f })

        // Use the same widths as drawStatementTableHeader for visual alignment.
        // Columns RTL: م | التاريخ | نوع العملية | رقم | البيان | مدين | دائن | الرصيد
        val widths = floatArrayOf(0.04f, 0.10f, 0.13f, 0.08f, 0.27f, 0.12f, 0.12f, 0.14f)
        var x = left + totalW
        // Column 0 (م) is empty; column 1 (التاريخ) holds the totals label.
        val totalsLbl = label(settings, "stmt_total", "الإجمالي")
        val labelXEnd = x - widths[0] * totalW
        drawCenteredText(c, totalsLbl,
            labelXEnd - widths[1] * totalW / 2f, yIn + 17f, 10f, BRAND, bold = true)

        // Skip ahead to the debit column index = 5
        x = left + totalW
        for (i in 0 until 5) x -= widths[i] * totalW
        // x now sits at the LEFT edge of "البيان"; subtract 1 more to reach debit's right edge.
        // Debit column
        val debW = widths[5] * totalW
        x -= debW
        drawCenteredText(c, fmtMoney(totalDebit),
            x + debW / 2f, yIn + 17f, 10f, DEBIT, bold = true)
        // Credit column
        val crdW = widths[6] * totalW
        x -= crdW
        drawCenteredText(c, fmtMoney(totalCredit),
            x + crdW / 2f, yIn + 17f, 10f, CREDIT, bold = true)
        // Balance column
        val balW = widths[7] * totalW
        x -= balW
        drawCenteredText(c, balanceLabel(finalBalance),
            x + balW / 2f, yIn + 17f, 10f,
            if (finalBalance > 0) DEBIT else if (finalBalance < 0) CREDIT else INK,
            bold = true)
        return yIn + rowH + 18f
    }

    /** Qty-summary block: heading + chip row (sales / returns / net qty),
     *  modeled after the web's `Qty summary block` (section 4 in
     *  `_statement_content.html`). Only emitted when at least one chip
     *  has a meaningful value. */
    private fun drawStatementQtySummary(
        c: Canvas, salesQty: Double, returnsQty: Double,
        settings: JSONObject?, yIn: Float
    ): Float {
        val netQty = salesQty - returnsQty
        if (salesQty == 0.0 && returnsQty == 0.0) return yIn

        val left = MARGIN_L.toFloat()
        val totalW = CONTENT_W.toFloat()
        var y = yIn

        // Section heading — bordered band matching the web's section_heading.
        val hbH = 22f
        c.drawRoundRect(RectF(left, y, left + totalW, y + hbH), 4f, 4f,
            paint(BRAND_SOFT).apply { style = Paint.Style.FILL })
        drawCenteredText(c,
            label(settings, "type_summary_title", "ملخّص أنواع العمليات"),
            left + totalW / 2f, y + 15f, 11f, BRAND, bold = true)
        y += hbH + 8f

        // Three chips: sales_qty | returns_qty | net_qty
        data class Chip(val label: String, val value: String, val color: Int)
        val chips = mutableListOf<Chip>()
        chips += Chip(label(settings, "qty_sales_total", "إجمالي كمية المبيعات"),
            fmtQty(salesQty), BRAND)
        chips += Chip(label(settings, "qty_returns_total", "إجمالي كمية المرتجعات"),
            fmtQty(returnsQty), RETURN_C)
        chips += Chip(label(settings, "qty_net_total", "صافي الكمية (مبيعات − مرتجعات)"),
            fmtQty(netQty),
            if (netQty > 0) BRAND else if (netQty < 0) RETURN_C else INK)

        val chipH = 44f
        val gap = 8f
        val chipW = (totalW - gap * (chips.size - 1)) / chips.size
        var x = left + totalW
        for (chip in chips) {
            x -= chipW
            val rect = RectF(x, y, x + chipW, y + chipH)
            c.drawRoundRect(rect, 8f, 8f,
                paint(STRIPE).apply { style = Paint.Style.FILL })
            c.drawRoundRect(rect, 8f, 8f,
                paint(LINE).apply { style = Paint.Style.STROKE; strokeWidth = 0.6f })
            c.drawRect(RectF(x, y, x + chipW, y + 4f),
                paint(chip.color).apply { style = Paint.Style.FILL })
            drawCenteredText(c, chip.label,
                x + chipW / 2f, y + 18f, 9f, MUTED)
            drawCenteredText(c, chip.value,
                x + chipW / 2f, y + 35f, 11f, chip.color, bold = true)
            x -= gap
        }
        return y + chipH + 16f
    }

    /** Closing chips — final balance + movement count, matching the
     *  web's `Closing chips` (section 5 in `_statement_content.html`).
     *  Section 4 (qty summary) lives in `drawStatementQtySummary` above. */
    private fun drawStatementClosingChips(
        c: Canvas, finalBal: Double, movementCount: Int,
        totalSales: Double, totalReturns: Double,
        salesQty: Double, returnsQty: Double,
        settings: JSONObject?, yIn: Float
    ): Float {
        val left = MARGIN_L.toFloat()
        val totalW = CONTENT_W.toFloat()
        data class Chip(val label: String, val value: String, val color: Int)
        val chips = mutableListOf<Chip>()
        chips += Chip(label(settings, "footer_final_balance", "الرصيد النهائي"),
            balanceLabel(finalBal),
            if (finalBal > 0) DEBIT else if (finalBal < 0) CREDIT else INK)
        chips += Chip(label(settings, "footer_movements_count", "عدد الحركات"),
            "$movementCount", INK)

        val chipH = 44f
        val gap = 8f
        val chipW = (totalW - gap * (chips.size - 1)) / chips.size
        var x = left + totalW
        for (chip in chips) {
            x -= chipW
            val rect = RectF(x, yIn, x + chipW, yIn + chipH)
            c.drawRoundRect(rect, 8f, 8f,
                paint(STRIPE).apply { style = Paint.Style.FILL })
            c.drawRoundRect(rect, 8f, 8f,
                paint(LINE).apply { style = Paint.Style.STROKE; strokeWidth = 0.6f })
            // 4-pt accent bar at top
            c.drawRect(RectF(x, yIn, x + chipW, yIn + 4f),
                paint(chip.color).apply { style = Paint.Style.FILL })
            drawCenteredText(c, chip.label,
                x + chipW / 2f, yIn + 18f, 9f, MUTED)
            drawCenteredText(c, chip.value,
                x + chipW / 2f, yIn + 35f, 11f, chip.color, bold = true)
            x -= gap
        }
        return yIn + chipH + 16f
    }

    // ──────────────────────────────────────────────────────────────────
    // SHARED PIECES
    // ──────────────────────────────────────────────────────────────────

    private fun drawBrandStripe(c: Canvas): Float {
        val p = paint(BRAND).apply { style = Paint.Style.FILL }
        c.drawRect(0f, 0f, PAGE_W.toFloat(), 4f, p)
        return MARGIN_T.toFloat()
    }

    private fun drawCompanyHeader(c: Canvas, comp: JSONObject?,
                                   settings: JSONObject?, yIn: Float): Float {
        // Dart already provides defaults via LocalDb.getBranding(); we
        // accept whatever it sends — even an empty string — so the user
        // sees exactly what they configured on the web. Visibility now
        // mirrors the `show.*` flags from /invoice-settings exactly.
        val name    = comp?.optString("name",    "") ?: ""
        val tagline = comp?.optString("tagline", "") ?: ""
        val addr    = comp?.optString("address", "") ?: ""
        val phone   = comp?.optString("phone",   "") ?: ""
        val taxId   = comp?.optString("tax_id",  "") ?: ""

        val cx = MARGIN_L + CONTENT_W / 2f
        var y = yIn + 4f

        // Logo — gated by `show.logo` (true by default).
        if (showFlag(settings, "logo", true)) {
            val logo = ensureLogo()
            if (logo != null) {
                val logoH = 60f
                val ratio = logo.width.toFloat() / logo.height.toFloat()
                val logoW = logoH * ratio
                val right = (MARGIN_L + CONTENT_W).toFloat()
                val rect = RectF(right - logoW, y, right, y + logoH)
                c.drawBitmap(logo, null, rect,
                    Paint(Paint.ANTI_ALIAS_FLAG or Paint.FILTER_BITMAP_FLAG))
            }
        }

        y += 14f
        if (name.isNotEmpty() && showFlag(settings, "company_name", true)) {
            drawCenteredText(c, name, cx, y, 20f, BRAND, bold = true)
            y += 14f
        }
        if (tagline.isNotEmpty() && showFlag(settings, "company_tagline", false)) {
            drawCenteredText(c, tagline, cx, y, 9f, MUTED)
            y += 12f
        }
        if (addr.isNotEmpty() && showFlag(settings, "company_address", true)) {
            drawCenteredText(c, addr, cx, y, 10f, INK)
            y += 12f
        }
        if (phone.isNotEmpty() && showFlag(settings, "company_tel", true)) {
            drawCenteredText(c, "هاتف $phone", cx, y, 11f, BRAND, bold = true)
            y += 14f
        }
        if (taxId.isNotEmpty() && showFlag(settings, "company_tax_id", false)) {
            drawCenteredText(c, "رقم البطاقة الضريبيّة $taxId", cx, y, 9f, MUTED)
            y += 12f
        }
        return y + 4f
    }

    private fun drawInvoiceInfoCard(
        c: Canvas, header: JSONObject?, customer: JSONObject?,
        settings: JSONObject?, yIn: Float
    ): Float {
        val left = MARGIN_L.toFloat()
        val right = (MARGIN_L + CONTENT_W).toFloat()
        val cardH = 88f
        val rect = RectF(left, yIn, right, yIn + cardH)
        c.drawRoundRect(rect, 6f, 6f, paint(STRIPE).apply {
            style = Paint.Style.FILL
        })
        c.drawRoundRect(rect, 6f, 6f, paint(LINE).apply {
            style = Paint.Style.STROKE; strokeWidth = 0.6f
        })

        // RIGHT side: customer info (since RTL, "right" reads first).
        // Each field obeys its own `show.*` flag from /invoice-settings.
        val pad = 12f
        val rRight = right - pad
        var ty = yIn + pad + 12f
        val custName = customer?.optString("name", "") ?: ""
        if (custName.isNotEmpty() && showFlag(settings, "client_name", true)) {
            drawRtlText(c, label(settings, "client_name", "اسم العميل") + " : ",
                rRight, ty, 11f, MUTED,
                value = custName, valueSize = 13f, valueColor = INK,
                valueBold = true)
            ty += 16f
        }

        val docTitle = header?.optString("doc_title", "فاتورة بيع") ?: "فاتورة بيع"
        val operCode = header?.optString("oper_code", "") ?: ""
        val dateIso = header?.optString("date_iso", "") ?: ""

        if (dateIso.isNotEmpty() && showFlag(settings, "oper_date", true)) {
            drawRtlText(c, label(settings, "oper_date", "التاريخ") + " : ",
                rRight, ty, 10f, MUTED,
                value = dateIso, valueSize = 11f, valueColor = INK)
            ty += 14f
        }

        // Due date — Dart already strips the value when dueDate <= date,
        // so by the time it reaches us non-empty means it's a real
        // future date. Still gated by show.due_date.
        val dueDateIso = header?.optString("due_date_iso", "") ?: ""
        if (dueDateIso.isNotEmpty() && dueDateIso != "-"
            && showFlag(settings, "due_date", true)) {
            drawRtlText(c, label(settings, "due_date", "تاريخ الاستحقاق") + " : ",
                rRight, ty, 10f, MUTED,
                value = dueDateIso, valueSize = 11f, valueColor = RETURN_C,
                valueBold = true)
            ty += 14f
        }

        // Customer extras (code, phone) + extra header meta (user, warehouse).
        // Mirrors the info-bar fields exposed by the web's `info_cells`.
        // Each one is gated by its own `show.*` flag — keys match the web.
        val code = customer?.optString("code", "") ?: ""
        val phone = customer?.optString("phone", "") ?: ""
        val userName = header?.optString("user_name", "") ?: ""
        val warehouse = header?.optString("warehouse", "") ?: ""
        val extras = mutableListOf<String>()
        if (code.isNotEmpty() && code != "0"
            && showFlag(settings, "client_code", false)) {
            extras.add(label(settings, "client_code", "كود العميل") + " : $code")
        }
        if (phone.isNotEmpty() && showFlag(settings, "client_phone", false)) {
            extras.add("هاتف : $phone")
        }
        if (userName.isNotEmpty() && showFlag(settings, "user_name", false)) {
            extras.add("بواسطة : $userName")
        }
        if (warehouse.isNotEmpty() && showFlag(settings, "warehouse", false)) {
            extras.add(label(settings, "warehouse", "المخزن") + " : $warehouse")
        }
        if (extras.isNotEmpty()) {
            drawTextRTL(c, extras.joinToString("    "), rRight, ty, 9.5f, INK)
        }

        // LEFT side: type pill + barcode (each gated by its show flag).
        val isReturn = (header?.optString("doc_title", "") ?: "").contains("مرتجع")
        val showInvType = showFlag(settings, "invoice_type", true)
        val pillY = yIn + pad + 2f
        val pillW = 100f
        val pillH = 24f
        val pillX = left + pad
        if (showInvType) {
            val pillRect = RectF(pillX, pillY, pillX + pillW, pillY + pillH)
            c.drawRoundRect(pillRect, 12f, 12f,
                paint(if (isReturn) RETURN_C else BRAND).apply { style = Paint.Style.FILL })
            drawCenteredText(c, docTitle,
                pillX + pillW / 2f, pillY + 16f, 10.5f, Color.WHITE, bold = true)
        }

        // Barcode (Code-128) of the oper number — matches the web's
        // LibreBarcode128 visual, but generated as a real bitmap so any
        // POS scanner can read it. Gated by show.barcode (default ON).
        val showBarcode = showFlag(settings, "barcode", true)
        if (showBarcode && operCode.isNotEmpty() && operCode != "— محلّيّة —") {
            // Sized to roughly match the web's `fs_barcode` (default 26pt
            // tall, ~80pt wide for a 7-digit code). Previously 32×130
            // which read as visually larger than the server's barcode.
            // Caller-side height now reads `style.fs_barcode_num` from
            // settings (default 22) so users can tune via the web form.
            val barTop = pillY + pillH + 4f
            val barH = styleNum(settings, "fs_barcode_num", 22f).coerceIn(14f, 36f)
            val barW = (pillW * 0.85f).coerceAtLeast(70f)
            val barX = pillX + (pillW - barW) / 2f
            try {
                // Bitmap is at natural module width (1 px / bar), height
                // matches our target. We then stretch it horizontally to
                // `barW` via the destination rect — no white padding
                // anywhere because ZXing was told MARGIN=0 and the source
                // has no slack pixels.
                val barcodeBitmap = generateCode128(operCode, barH.toInt())
                val srcRect = android.graphics.Rect(
                    0, 0, barcodeBitmap.width, barcodeBitmap.height)
                val dstRect = RectF(barX, barTop, barX + barW, barTop + barH)
                val barPaint = Paint().apply {
                    isAntiAlias = false
                    isFilterBitmap = false
                    isDither = false
                }
                c.drawBitmap(barcodeBitmap, srcRect, dstRect, barPaint)
                drawCenteredText(c, operCode,
                    pillX + pillW / 2f, barTop + barH + 9f,
                    8.5f, INK, bold = true)
            } catch (e: Throwable) {
                // ZXing rejects non-printable input — fall back to plain
                // text rendering of the number so we don't break the page.
                drawTextLTR(c, "رقم الفاتورة", pillX, barTop + 8f, 8f, MUTED)
                drawTextLTR(c, operCode, pillX, barTop + 24f, 14f, BRAND,
                    bold = true)
            }
        } else if (operCode.isNotEmpty()) {
            // Local-only invoice (not yet pushed) — show the placeholder
            // text instead of trying to generate a barcode for it.
            val numY = pillY + pillH + 8f
            drawTextLTR(c, "رقم الفاتورة", pillX, numY + 8f, 8f, MUTED)
            drawTextLTR(c, operCode, pillX, numY + 22f, 11f, BRAND, bold = true)
        }

        return yIn + cardH + 14f
    }

    /** Generate a Code-128 barcode bitmap with NO quiet zone and NO
     *  scaling-induced whitespace. The trick: encode at the natural
     *  module width first (each bar = 1 pixel) so ZXing has no slack to
     *  pad with white pixels, then return THAT bitmap. The caller scales
     *  it up via `Canvas.drawBitmap(bmp, src, dstRectF, paint)` which
     *  uses pixel-perfect linear scaling — bars stretch but remain
     *  edge-to-edge with no implicit margin. */
    private fun generateCode128(content: String, height: Int): Bitmap {
        val writer = Code128Writer()
        val hints = mutableMapOf<com.google.zxing.EncodeHintType, Any>()
        hints[com.google.zxing.EncodeHintType.MARGIN] = 0
        // Pass width=0 so ZXing returns the matrix at its natural module
        // width — no padding, no stretching, exactly one pixel per bar.
        val matrix = writer.encode(content, BarcodeFormat.CODE_128,
            0, height, hints)
        val w = matrix.width
        val bmp = Bitmap.createBitmap(w, height, Bitmap.Config.ARGB_8888)
        for (x in 0 until w) {
            for (y in 0 until height) {
                bmp.setPixel(x, y,
                    if (matrix[x, y]) Color.BLACK else Color.WHITE)
            }
        }
        return bmp
    }

    // ── Items table ────────────────────────────────────────────────

    /** Draws JUST the table header row. Returns y AFTER the header. */
    private fun drawItemsTableHeader(c: Canvas, settings: JSONObject?,
                                      yIn: Float, anyDiscount: Boolean): Float {
        val widths: FloatArray
        val heads: List<String>
        val hIdx   = colLabel(settings, "items", "idx",   label(settings, "col_index",     "م"))
        val hName  = colLabel(settings, "items", "name",  label(settings, "col_item_name", "اسم الصنف"))
        val hQty   = colLabel(settings, "items", "qty",   label(settings, "col_qty",       "الكمية"))
        val hPrice = colLabel(settings, "items", "price", label(settings, "col_price",     "السعر"))
        val hDisc  = colLabel(settings, "items", "disc",  label(settings, "disc_value",    "قيمة الخصم"))
        val hTotal = colLabel(settings, "items", "value", label(settings, "col_value",     "الإجمالي"))
        if (anyDiscount) {
            widths = floatArrayOf(0.05f, 0.40f, 0.09f, 0.14f, 0.13f, 0.19f)
            heads  = listOf(hIdx, hName, hQty, hPrice, hDisc, hTotal)
        } else {
            widths = floatArrayOf(0.05f, 0.48f, 0.10f, 0.16f, 0.21f)
            heads  = listOf(hIdx, hName, hQty, hPrice, hTotal)
        }
        val left = MARGIN_L.toFloat()
        val totalW = CONTENT_W.toFloat()
        val rowH = 22f
        c.drawRect(RectF(left, yIn, left + totalW, yIn + rowH),
            paint(BRAND).apply { style = Paint.Style.FILL })
        var x = left + totalW
        for (i in heads.indices) {
            val w = widths[i] * totalW
            x -= w
            drawCenteredText(c, heads[i], x + w / 2f, yIn + 15f, 10f, Color.WHITE,
                bold = true)
        }
        return yIn + rowH
    }

    /** Draws ONE data row at yIn. Returns y AFTER the row. */
    private fun drawItemRow(c: Canvas, ln: JSONObject, index: Int,
                             anyDiscount: Boolean, yIn: Float,
                             showCodeSuffix: Boolean = false): Float {
        val widths: FloatArray = if (anyDiscount)
            floatArrayOf(0.05f, 0.40f, 0.09f, 0.14f, 0.13f, 0.19f)
        else
            floatArrayOf(0.05f, 0.48f, 0.10f, 0.16f, 0.21f)
        val left = MARGIN_L.toFloat()
        val totalW = CONTENT_W.toFloat()
        val rowH = 22f
        val qty   = ln.optDouble("qty", 0.0)
        val price = ln.optDouble("price", 0.0)
        val disc  = ln.optDouble("disc_value", 0.0)
        val name  = ln.optString("name", "").trim()
        val code  = ln.optString("code", "").trim()
        // Append "*<code>" only when the user explicitly asked for it
        // via /invoice-settings → "كود الصنف بجانب الاسم". Otherwise
        // show the bare item name. Default off — the user complained
        // the suffix is noise on most invoices.
        val displayName = if (showCodeSuffix && code.isNotEmpty()
                              && !name.endsWith(code))
            "$name *$code" else name
        val lineTotal = ln.optDouble("line_total",
            if (qty > 0 && price > 0) qty * price else 0.0)
        val cells = if (anyDiscount) listOf(
            "${index + 1}", displayName, fmtQty(qty), fmtMoney(price),
            if (disc > 0.0) fmtMoney(disc) else "—", fmtMoney(lineTotal)
        ) else listOf(
            "${index + 1}", displayName, fmtQty(qty), fmtMoney(price),
            fmtMoney(lineTotal)
        )
        val zebra = index % 2 == 1
        if (zebra) {
            c.drawRect(RectF(left, yIn, left + totalW, yIn + rowH),
                paint(STRIPE).apply { style = Paint.Style.FILL })
        }
        var x = left + totalW
        val nameColIdx = 1
        val totalColIdx = cells.size - 1
        for (col in cells.indices) {
            val w = widths[col] * totalW
            x -= w
            if (col == nameColIdx) {
                drawTextRTL(c, cells[col], x + w - 6f, yIn + 15f, 9.5f, INK)
            } else {
                drawCenteredText(c, cells[col], x + w / 2f, yIn + 15f, 9.5f,
                    INK, bold = (col == totalColIdx))
            }
        }
        c.drawLine(left, yIn + rowH, left + totalW, yIn + rowH,
            paint(LINE).apply { strokeWidth = 0.3f })
        return yIn + rowH
    }

    /** Slim banner for invoice continuation pages — "تابع — فاتورة #X". */
    private fun drawInvoiceContinuationBanner(c: Canvas, operCode: String,
                                               isReturn: Boolean, yIn: Float): Float {
        val left = MARGIN_L.toFloat()
        val right = (MARGIN_L + CONTENT_W).toFloat()
        val h = 24f
        val rect = RectF(left, yIn, right, yIn + h)
        c.drawRoundRect(rect, 4f, 4f,
            paint(if (isReturn) RETURN_C else BRAND).apply { style = Paint.Style.FILL })
        val docLabel = if (isReturn) "مرتجع" else "فاتورة"
        val txt = if (operCode.isNotEmpty()) "تابع — $docLabel #$operCode"
                  else "تابع — $docLabel"
        drawTextRTL(c, txt, right - 12f, yIn + 16f, 11f, Color.WHITE, bold = true)
        return yIn + h + 8f
    }

    /** Page footer for non-final invoice pages. */
    private fun drawContinuationFooter(c: Canvas, pageNum: Int) {
        val cx = MARGIN_L + CONTENT_W / 2f
        val y = (PAGE_H - MARGIN_B - 12).toFloat()
        drawCenteredText(c, "صفحة $pageNum — تابع",
            cx, y, 9f, MUTED)
    }

    /** End marker that respects an upper-bound y (won't overwrite content). */
    private fun drawEndMarkerSafe(c: Canvas, text: String, minY: Float) {
        val cx = MARGIN_L + CONTENT_W / 2f
        val defaultY = (PAGE_H - MARGIN_B - 20).toFloat()
        val y = kotlin.math.max(defaultY, minY + 18f)
            .coerceAtMost((PAGE_H - MARGIN_B - 4).toFloat())
        c.drawLine(MARGIN_L + 80f, y - 12f, MARGIN_L + CONTENT_W - 80f, y - 12f,
            paint(LINE).apply { strokeWidth = 0.5f })
        drawCenteredText(c, "◆  $text  ◆", cx, y, 11f, BRAND, bold = true)
    }

    private fun drawItemsTable(c: Canvas, lines: JSONArray,
                                settings: JSONObject?, yIn: Float): Float {
        // Pre-pass: detect whether any line carries a discount AND the
        // user wants to see line discounts (show.line_discount flag).
        // The web template shows the column only when both conditions
        // are true.
        var anyDiscount = false
        if (showFlag(settings, "line_discount", true)) {
            for (i in 0 until lines.length()) {
                val ln = lines.getJSONObject(i)
                if (ln.optDouble("disc_value", 0.0) > 0.0) { anyDiscount = true; break }
            }
        }

        // Visual right→left columns: م | اسم الصنف | الكمية | السعر | [الخصم] | الإجمالي
        // Per-column labels live in `settings.columns.items[]` (NOT in
        // `labels.*`) — the web's `/invoice-settings → الأعمدة` tab
        // edits exactly that array. Falling back to `labels.*` and then
        // hard-coded defaults preserves visibility on legacy snapshots.
        val widths: FloatArray
        val heads: List<String>
        val hIdx   = colLabel(settings, "items", "idx",   label(settings, "col_index",     "م"))
        val hName  = colLabel(settings, "items", "name",  label(settings, "col_item_name", "اسم الصنف"))
        val hQty   = colLabel(settings, "items", "qty",   label(settings, "col_qty",       "الكمية"))
        val hPrice = colLabel(settings, "items", "price", label(settings, "col_price",     "السعر"))
        val hDisc  = colLabel(settings, "items", "disc",  label(settings, "disc_value",    "قيمة الخصم"))
        val hTotal = colLabel(settings, "items", "value", label(settings, "col_value",     "الإجمالي"))
        if (anyDiscount) {
            widths = floatArrayOf(0.05f, 0.40f, 0.09f, 0.14f, 0.13f, 0.19f)
            heads  = listOf(hIdx, hName, hQty, hPrice, hDisc, hTotal)
        } else {
            widths = floatArrayOf(0.05f, 0.48f, 0.10f, 0.16f, 0.21f)
            heads  = listOf(hIdx, hName, hQty, hPrice, hTotal)
        }
        val left = MARGIN_L.toFloat()
        val totalW = CONTENT_W.toFloat()
        val rowH = 22f
        var y = yIn

        // Header row
        c.drawRect(RectF(left, y, left + totalW, y + rowH),
            paint(BRAND).apply { style = Paint.Style.FILL })
        var x = left + totalW
        for (i in heads.indices) {
            val w = widths[i] * totalW
            x -= w  // RTL: walk from right
            drawCenteredText(c, heads[i], x + w / 2f, y + 15f, 10f, Color.WHITE,
                bold = true)
        }
        y += rowH

        // Data rows
        for (i in 0 until lines.length()) {
            val ln = lines.getJSONObject(i)
            val qty   = ln.optDouble("qty", 0.0)
            val price = ln.optDouble("price", 0.0)
            val disc  = ln.optDouble("disc_value", 0.0)
            val name  = ln.optString("name", "").trim()
            val code  = ln.optString("code", "").trim()
            // Suffix gated by show.item_code_suffix (default off).
            val showSfx = showFlag(settings, "item_code_suffix", false)
            val displayName = if (showSfx && code.isNotEmpty()
                                  && !name.endsWith(code))
                "$name *$code" else name
            val lineTotal = ln.optDouble("line_total",
                if (qty > 0 && price > 0) qty * price else 0.0)

            val cells = if (anyDiscount) {
                listOf(
                    "${i + 1}",
                    displayName,
                    fmtQty(qty),
                    fmtMoney(price),
                    if (disc > 0.0) fmtMoney(disc) else "—",
                    fmtMoney(lineTotal)
                )
            } else {
                listOf(
                    "${i + 1}",
                    displayName,
                    fmtQty(qty),
                    fmtMoney(price),
                    fmtMoney(lineTotal)
                )
            }
            val zebra = i % 2 == 1
            if (zebra) {
                c.drawRect(RectF(left, y, left + totalW, y + rowH),
                    paint(STRIPE).apply { style = Paint.Style.FILL })
            }
            x = left + totalW
            val nameColIdx = 1
            val totalColIdx = cells.size - 1
            for (col in cells.indices) {
                val w = widths[col] * totalW
                x -= w
                if (col == nameColIdx) {
                    // item name — right-aligned within cell
                    drawTextRTL(c, cells[col], x + w - 6f, y + 15f, 9.5f, INK)
                } else {
                    drawCenteredText(c, cells[col], x + w / 2f, y + 15f, 9.5f,
                        INK, bold = (col == totalColIdx))
                }
            }
            // bottom border
            c.drawLine(left, y + rowH, left + totalW, y + rowH,
                paint(LINE).apply { strokeWidth = 0.3f })
            y += rowH
        }
        return y + 8f
    }

    // ── Invoice totals ─────────────────────────────────────────────

    /**
     * Mirrors the web template's `_finalize` block exactly:
     *   • Right card (RTL first):
     *       - عدد القطع
     *       - الخصم  (only when discount > 0)
     *       - السابق له/عليه  (only when balance is known)
     *       - إجمالي الحساب عليه  ← emphasis (brand bg, white)
     *   • Left card:
     *       - صافي الفاتورة  ← emphasis at TOP, then padded white
     *
     * Both cards share the same outer height — emphasis-at-bottom on
     * the right, emphasis-at-top on the left, with the rest filled by
     * data rows or empty space.
     */
    private fun drawInvoiceTotals(
        c: Canvas, totals: JSONObject?, settings: JSONObject?, yIn: Float,
        isReturn: Boolean
    ): Float {
        val gross         = totals?.optDouble("gross",         0.0) ?: 0.0
        val discount      = totals?.optDouble("discount",      0.0) ?: 0.0
        val linesDiscount = totals?.optDouble("lines_discount", 0.0) ?: 0.0
        val surcharge     = totals?.optDouble("surcharge",     0.0) ?: 0.0
        val tax           = totals?.optDouble("tax",           0.0) ?: 0.0
        val net           = totals?.optDouble("net",           0.0) ?: 0.0
        val itemCount     = totals?.optInt("item_count", 0) ?: 0
        val previous      = totals?.optDouble("previous",   Double.NaN) ?: Double.NaN
        val newBalance    = totals?.optDouble("new_balance", Double.NaN) ?: Double.NaN
        val totalQty      = totals?.optDouble("total_qty",  0.0) ?: 0.0

        val left = MARGIN_L.toFloat()
        val right = (MARGIN_L + CONTENT_W).toFloat()
        val gap = 8f
        val cardW = (CONTENT_W - gap) / 2f
        val rowH = 22f
        val emphasisH = 34f

        // Build the right-card row list. Each row is gated by its own
        // `show.<id>` flag (matching the web's `totals_values` keys), so
        // toggling a row off in /invoice-settings → "الإجماليات" tab
        // hides it on mobile too.
        val rRows = mutableListOf<Triple<String, String, Int>>()
        if (itemCount > 0 && showFlag(settings, "item_count", true)) {
            rRows.add(Triple(label(settings, "item_count", "عدد الأصناف"),
                "$itemCount", INK))
        }
        if (showFlag(settings, "total_qty", true)) {
            rRows.add(Triple(label(settings, "total_qty", "عدد القطع"),
                fmtQty(totalQty), INK))
        }
        if (gross > 0 && (discount > 0 || surcharge > 0 || tax > 0)
            && showFlag(settings, "oper_value", true)) {
            rRows.add(Triple(label(settings, "oper_value", "الإجمالي"),
                fmtMoney(gross), INK))
        }
        if (linesDiscount > 0 && showFlag(settings, "line_discount", true)) {
            rRows.add(Triple("خصم الأصناف", "- ${fmtMoney(linesDiscount)}", DEBIT))
        }
        if (discount > 0 && showFlag(settings, "disc_value", true)) {
            rRows.add(Triple(label(settings, "disc_value", "قيمة الخصم"),
                "- ${fmtMoney(discount)}", DEBIT))
        }
        if (surcharge > 0 && showFlag(settings, "add_value", false)) {
            rRows.add(Triple(label(settings, "add_value", "إضافة"),
                "+ ${fmtMoney(surcharge)}", INK))
        }
        if (tax > 0 && showFlag(settings, "tax_value", false)) {
            rRows.add(Triple(label(settings, "tax_value", "الضريبة"),
                "+ ${fmtMoney(tax)}", INK))
        }
        val hasPrev = !previous.isNaN() && !newBalance.isNaN()
        if (hasPrev && showFlag(settings, "prev_balance", true)) {
            val color = if (previous > 0) DEBIT
                        else if (previous < 0) CREDIT else INK
            rRows.add(Triple(label(settings, "prev_balance", "السابق"),
                balanceLabel(previous), color))
        }

        // Card height — picks the larger of right/left to keep both
        // visually equal. Right has N data rows + emphasis; left has
        // emphasis only.
        val rightHeight = rRows.size * rowH + emphasisH
        val leftHeight = emphasisH + (rRows.size * rowH).coerceAtLeast(0f)
        val cardHeight = kotlin.math.max(rightHeight, leftHeight)

        // ── RIGHT card ───────────────────────────────────────────
        val rxRight = right
        val rxLeft = right - cardW
        val rRect = RectF(rxLeft, yIn, rxRight, yIn + cardHeight)
        c.drawRoundRect(rRect, 6f, 6f,
            paint(Color.WHITE).apply { style = Paint.Style.FILL })
        c.drawRoundRect(rRect, 6f, 6f,
            paint(LINE).apply { style = Paint.Style.STROKE; strokeWidth = 0.6f })

        var ry = yIn + 14f
        for ((lbl, vl, color) in rRows) {
            drawTextRTL(c, lbl, rxRight - 12f, ry, 10f, MUTED)
            drawTextLTR(c, vl, rxLeft + 12f, ry, 11f, color, bold = true)
            c.drawLine(rxLeft + 6f, ry + 6f, rxRight - 6f, ry + 6f,
                paint(LINE).apply { strokeWidth = 0.3f })
            ry += rowH
        }
        // Emphasis row at bottom: إجمالي الحساب (or fallback to net if
        // we don't know the balance — single-card mode would be ugly so
        // we always emit something here).
        val rEmphY = yIn + cardHeight - emphasisH
        c.drawRoundRect(RectF(rxLeft, rEmphY, rxRight, yIn + cardHeight), 6f, 6f,
            paint(BRAND).apply { style = Paint.Style.FILL })
        c.drawRect(RectF(rxLeft, rEmphY, rxRight, rEmphY + 6f),
            paint(BRAND).apply { style = Paint.Style.FILL })
        if (hasPrev) {
            drawTextRTL(c, label(settings, "account_total", "إجمالي الحساب"),
                rxRight - 12f, rEmphY + 21f, 11f, Color.WHITE, bold = true)
            drawTextLTR(c, balanceLabel(newBalance),
                rxLeft + 12f, rEmphY + 23f, 13f, Color.WHITE, bold = true)
        } else {
            // No balance data — show Net here instead.
            drawTextRTL(c,
                label(settings, "net_value",
                    if (isReturn) "صافي المرتجع" else "صافي الفاتورة"),
                rxRight - 12f, rEmphY + 21f, 11f, Color.WHITE, bold = true)
            drawTextLTR(c, fmtMoney(net),
                rxLeft + 12f, rEmphY + 23f, 13f, Color.WHITE, bold = true)
        }

        // ── LEFT card: صافي الفاتورة emphasis at TOP, empty below ──
        // (Only when we have the balance card on the right; otherwise
        // the right card already showed the net.)
        if (hasPrev) {
            val lxLeft = left
            val lxRight = left + cardW
            val lRect = RectF(lxLeft, yIn, lxRight, yIn + cardHeight)
            c.drawRoundRect(lRect, 6f, 6f,
                paint(Color.WHITE).apply { style = Paint.Style.FILL })
            c.drawRoundRect(lRect, 6f, 6f,
                paint(LINE).apply { style = Paint.Style.STROKE; strokeWidth = 0.6f })

            // Emphasis row at top.
            val lEmphRect = RectF(lxLeft, yIn, lxRight, yIn + emphasisH)
            c.drawRoundRect(lEmphRect, 6f, 6f,
                paint(if (isReturn) RETURN_C else BRAND).apply { style = Paint.Style.FILL })
            // Square the bottom corners of the emphasis row.
            c.drawRect(RectF(lxLeft, yIn + emphasisH - 6f, lxRight, yIn + emphasisH),
                paint(if (isReturn) RETURN_C else BRAND).apply { style = Paint.Style.FILL })
            drawTextRTL(c,
                label(settings, "net_value",
                    if (isReturn) "صافي المرتجع" else "صافي الفاتورة"),
                lxRight - 12f, yIn + 21f, 11f, Color.WHITE, bold = true)
            drawTextLTR(c, fmtMoney(net),
                lxLeft + 12f, yIn + 23f, 13f, Color.WHITE, bold = true)
        }

        return yIn + cardHeight + 14f
    }

    private fun drawNotes(c: Canvas, notes: String, yIn: Float): Float {
        val left = MARGIN_L.toFloat()
        val right = (MARGIN_L + CONTENT_W).toFloat()
        val h = 36f
        c.drawRect(RectF(left, yIn, right, yIn + h),
            paint(Color.rgb(0xFF, 0xFB, 0xEB)).apply { style = Paint.Style.FILL })
        c.drawRect(RectF(right - 3f, yIn, right, yIn + h),
            paint(RETURN_C).apply { style = Paint.Style.FILL })
        drawTextRTL(c, "ملاحظات : $notes", right - 12f, yIn + 22f, 10f, INK)
        return yIn + h + 8f
    }

    private fun drawEndMarker(c: Canvas, text: String) {
        val cx = MARGIN_L + CONTENT_W / 2f
        val y = (PAGE_H - MARGIN_B - 20).toFloat()
        c.drawLine(MARGIN_L + 80f, y - 12f, MARGIN_L + CONTENT_W - 80f, y - 12f,
            paint(LINE).apply { strokeWidth = 0.5f })
        drawCenteredText(c, "◆  $text  ◆", cx, y, 11f, BRAND, bold = true)
    }

    // ── Statement pieces ──────────────────────────────────────────────

    private fun drawStatementHeader(
        c: Canvas, comp: JSONObject?, period: JSONObject?,
        settings: JSONObject?, yIn: Float
    ): Float {
        var y = drawCompanyHeader(c, comp, settings, yIn)
        // Title chip pulls its label from settings.labels.report_title so
        // a user can rename "كشف حساب" globally on /statement-settings.
        val left = MARGIN_L.toFloat()
        val right = (MARGIN_L + CONTENT_W).toFloat()
        val from = period?.optString("from", "") ?: ""
        val to = period?.optString("to", "") ?: ""
        val title = label(settings, "report_title", "كشف حساب")
        if (from.isNotEmpty() && to.isNotEmpty()) {
            val chipH = 22f
            val chipW = 200f
            val chipRect = RectF(right - chipW, y, right, y + chipH)
            c.drawRoundRect(chipRect, 4f, 4f,
                paint(BRAND).apply { style = Paint.Style.FILL })
            drawCenteredText(c, "$title  •  $from → $to",
                right - chipW / 2f, y + 15f, 10f, Color.WHITE, bold = true)
            y += chipH + 10f
        }
        return y
    }

    private fun drawStatementContinuation(
        c: Canvas, customer: JSONObject?, settings: JSONObject?, yIn: Float
    ): Float {
        val name = customer?.optString("name", "") ?: ""
        val right = (MARGIN_L + CONTENT_W).toFloat()
        val y = yIn + 14f
        drawTextRTL(c, label(settings, "report_title", "كشف حساب") + " — تابع: $name",
            right, y, 11f, BRAND, bold = true)
        c.drawLine(MARGIN_L.toFloat(), y + 6f, right, y + 6f,
            paint(LINE).apply { strokeWidth = 0.3f })
        return y + 14f
    }

    private fun drawCustomerBanner(
        c: Canvas, customer: JSONObject?, account: JSONObject?,
        settings: JSONObject?, yIn: Float
    ): Float {
        val left = MARGIN_L.toFloat()
        val right = (MARGIN_L + CONTENT_W).toFloat()
        val h = 56f
        // Hero (right side, wide)
        val heroW = CONTENT_W * 0.62f
        val heroRect = RectF(right - heroW, yIn, right, yIn + h)
        c.drawRoundRect(heroRect, 6f, 6f,
            paint(BRAND).apply { style = Paint.Style.FILL })
        val name = customer?.optString("name", "") ?: ""
        if (showFlag(settings, "client_name", true)) {
            drawTextRTL(c, label(settings, "info_customer_name", "اسم العميل"),
                right - 14f, yIn + 16f, 9f,
                Color.argb(204, 255, 255, 255))
            drawTextRTL(c, name, right - 14f, yIn + 36f, 14f, Color.WHITE,
                bold = true)
        }
        val code = customer?.optString("code", "") ?: ""
        val phone = customer?.optString("phone", "") ?: ""
        val extras = mutableListOf<String>()
        if (code.isNotEmpty() && code != "0"
            && showFlag(settings, "client_code", false)) {
            extras.add("كود : $code")
        }
        if (phone.isNotEmpty() && showFlag(settings, "client_phone", false)) {
            extras.add("هاتف : $phone")
        }
        if (extras.isNotEmpty()) {
            drawTextRTL(c, extras.joinToString("   •   "),
                right - 14f, yIn + 52f, 9f,
                Color.argb(204, 255, 255, 255))
        }

        // Balance card (left) — shows BOTH starting and current balances
        // when start is non-zero, mirroring the web's two info cells. The
        // mobile UI used to show only `current_balance`; the web's
        // `_account_card` block also exposes `start_balance` so the user
        // can see the period-opening figure at a glance.
        val balW = CONTENT_W * 0.36f
        val balRect = RectF(left, yIn, left + balW, yIn + h)
        c.drawRoundRect(balRect, 6f, 6f,
            paint(Color.WHITE).apply { style = Paint.Style.FILL })
        c.drawRoundRect(balRect, 6f, 6f,
            paint(LINE).apply { style = Paint.Style.STROKE; strokeWidth = 0.6f })
        val balance      = account?.optDouble("current_balance", 0.0) ?: 0.0
        val startBalance = account?.optDouble("start_balance",   0.0) ?: 0.0
        val balColor = if (balance > 0) DEBIT else if (balance < 0) CREDIT else INK
        val showStart = showFlag(settings, "start_balance", true)
        val showCurrent = showFlag(settings, "current_balance", true)
        val lblStart   = label(settings, "info_start_balance",   "الرصيد السابق")
        val lblCurrent = label(settings, "info_current_balance", "الرصيد الحالي")
        if (showStart && showCurrent && kotlin.math.abs(startBalance) > 0.01) {
            // Two-line layout: opening (top, small) + current (bottom, big).
            drawTextRTL(c, lblStart, left + balW - 12f, yIn + 14f, 8.5f, MUTED)
            val startColor = if (startBalance > 0) DEBIT
                             else if (startBalance < 0) CREDIT else INK
            drawTextRTL(c, balanceLabel(startBalance),
                left + balW - 12f, yIn + 26f, 9.5f, startColor)
            drawTextRTL(c, lblCurrent, left + balW - 12f, yIn + 38f, 8.5f, MUTED)
            drawTextRTL(c, balanceLabel(balance),
                left + balW - 12f, yIn + 51f, 12f, balColor, bold = true)
        } else if (showCurrent) {
            drawTextRTL(c, lblCurrent, left + balW - 12f, yIn + 16f, 9f, MUTED)
            drawTextRTL(c, balanceLabel(balance),
                left + balW - 12f, yIn + 38f, 14f, balColor, bold = true)
        } else if (showStart && kotlin.math.abs(startBalance) > 0.01) {
            drawTextRTL(c, lblStart, left + balW - 12f, yIn + 16f, 9f, MUTED)
            val startColor = if (startBalance > 0) DEBIT
                             else if (startBalance < 0) CREDIT else INK
            drawTextRTL(c, balanceLabel(startBalance),
                left + balW - 12f, yIn + 38f, 14f, startColor, bold = true)
        }
        return yIn + h + 12f
    }

    private fun drawKpiStrip(c: Canvas, totals: JSONObject?,
                              settings: JSONObject?, yIn: Float): Float {
        val left = MARGIN_L.toFloat()
        val totalW = CONTENT_W.toFloat()
        val gap = 6f
        val cellW = (totalW - 3 * gap) / 4f
        val h = 36f
        val labels = listOf(
            label(settings, "qty_sales_total",   "إجمالي كمية المبيعات"),
            label(settings, "qty_returns_total", "إجمالي كمية المرتجعات"),
            label(settings, "col_debit",         "مدين (عليه)"),
            label(settings, "col_credit",        "دائن (له)")
        )
        val keys = listOf("sales", "returns", "debit", "credit")
        val accents = listOf(BRAND, RETURN_C, DEBIT, CREDIT)
        // RTL: first item goes on the right
        for (i in 0..3) {
            val x = left + totalW - (cellW + gap) * (i + 1) + gap
            val rect = RectF(x, yIn, x + cellW, yIn + h)
            c.drawRoundRect(rect, 4f, 4f,
                paint(Color.WHITE).apply { style = Paint.Style.FILL })
            c.drawRoundRect(rect, 4f, 4f,
                paint(LINE).apply { style = Paint.Style.STROKE; strokeWidth = 0.5f })
            // Accent stripe on the right (RTL leading edge)
            c.drawRect(RectF(x + cellW - 3f, yIn, x + cellW, yIn + h),
                paint(accents[i]).apply { style = Paint.Style.FILL })
            drawTextRTL(c, labels[i], x + cellW - 8f, yIn + 14f, 9f, MUTED)
            val v = totals?.optDouble(keys[i], 0.0) ?: 0.0
            drawTextRTL(c, fmtMoney(v), x + cellW - 8f, yIn + 30f, 11f,
                accents[i], bold = true)
        }
        return yIn + h + 12f
    }

    private fun drawStatementTableHeader(c: Canvas, settings: JSONObject?,
                                          yIn: Float): Float {
        val widths = floatArrayOf(0.04f, 0.10f, 0.16f, 0.06f, 0.20f, 0.13f, 0.15f, 0.16f)
        // Per-column headers live in settings.columns.movements[] — that's
        // where the web's /statement-settings → الأعمدة tab stores them
        // (e.g. col_debit becomes "فاتورة", col_credit "دفعة / مرتجع").
        // We read columns first, then fall back to labels.col_*, then
        // to the hard-coded defaults.
        val heads = listOf(
            colLabel(settings, "movements", "idx",     label(settings, "col_idx",     "م")),
            colLabel(settings, "movements", "date",    label(settings, "col_date",    "التاريخ")),
            colLabel(settings, "movements", "type",    label(settings, "col_type",    "نوع العملية")),
            colLabel(settings, "movements", "code",    label(settings, "col_code",    "رقم")),
            colLabel(settings, "movements", "notes",   label(settings, "col_notes",   "البيان")),
            colLabel(settings, "movements", "debit",   label(settings, "col_debit",   "مدين (عليه)")),
            colLabel(settings, "movements", "credit",  label(settings, "col_credit",  "دائن (له)")),
            colLabel(settings, "movements", "balance", label(settings, "col_balance", "الرصيد"))
        )
        val left = MARGIN_L.toFloat()
        val totalW = CONTENT_W.toFloat()
        val rowH = 22f
        c.drawRect(RectF(left, yIn, left + totalW, yIn + rowH),
            paint(BRAND).apply { style = Paint.Style.FILL })
        var x = left + totalW
        for (i in heads.indices) {
            val w = widths[i] * totalW
            x -= w
            drawCenteredText(c, heads[i], x + w / 2f, yIn + 15f, 9.5f,
                Color.WHITE, bold = true)
        }
        return yIn + rowH
    }

    private fun drawStatementRow(
        c: Canvas, idx: Int, mv: JSONObject, running: Double, yIn: Float
    ): Float {
        val widths = floatArrayOf(0.04f, 0.10f, 0.16f, 0.06f, 0.20f, 0.13f, 0.15f, 0.16f)
        val left = MARGIN_L.toFloat()
        val totalW = CONTENT_W.toFloat()
        val rowH = 22f
        val isReturn = mv.optBoolean("is_return", false)
        val isPending = mv.optBoolean("_is_pending", false)
        val zebra = idx % 2 == 0
        val bg = when {
            isPending -> Color.rgb(0xFF, 0xF8, 0xE1)
            isReturn -> Color.rgb(0xFF, 0xF4, 0xEC)
            zebra -> STRIPE
            else -> Color.WHITE
        }
        c.drawRect(RectF(left, yIn, left + totalW, yIn + rowH),
            paint(bg).apply { style = Paint.Style.FILL })

        val debit = mv.optDouble("debit", 0.0)
        val credit = mv.optDouble("credit", 0.0)
        val sales = if (!isReturn && debit > 0) debit else null
        val paymentReturn = (if (isReturn) debit else 0.0) + credit

        val cells = listOf(
            "$idx",
            mv.optString("date_iso", mv.optString("date_int", "")),
            mv.optString("type_name", "").trim(),
            mv.optString("oper_code", "").toString(),
            mv.optString("notes", ""),
            sales?.let { fmtMoney(it) } ?: "-",
            if (paymentReturn > 0) fmtMoney(paymentReturn) else "-",
            fmtMoney(running)
        )

        var x = left + totalW
        for (i in cells.indices) {
            val w = widths[i] * totalW
            x -= w
            val color = when (i) {
                4 -> INK  // notes
                5 -> if (sales != null) INK else MUTED
                6 -> if (paymentReturn > 0) DEBIT else MUTED
                7 -> INK
                else -> if (i == 2 && isReturn) RETURN_C else INK
            }
            val bold = i in 5..7
            if (i == 4) {
                drawTextRTL(c, cells[i], x + w - 4f, yIn + 15f, 9f, color)
            } else if (i == 2) {
                // Type as colored badge
                val padX = 6f
                val badgeW = w - padX * 2
                val badgeRect = RectF(x + padX, yIn + 4f, x + padX + badgeW, yIn + rowH - 4f)
                c.drawRoundRect(badgeRect, 3f, 3f,
                    paint(if (isReturn) Color.rgb(0xFF, 0xED, 0xD5) else BADGE_BG)
                        .apply { style = Paint.Style.FILL })
                drawCenteredText(c, cells[i],
                    x + w / 2f, yIn + 15f, 8.5f,
                    if (isReturn) RETURN_C else BRAND, bold = true)
            } else {
                drawCenteredText(c, cells[i],
                    x + w / 2f, yIn + 15f, 9f, color, bold = bold)
            }
        }
        c.drawLine(left, yIn + rowH, left + totalW, yIn + rowH,
            paint(LINE).apply { strokeWidth = 0.3f })
        return yIn + rowH
    }

    private fun drawPageNumberFooter(c: Canvas, page: Int, hasMore: Boolean) {
        val cx = MARGIN_L + CONTENT_W / 2f
        val y = (PAGE_H - 18).toFloat()
        drawCenteredText(c, "صفحة $page" + (if (hasMore) " — يتبع" else ""),
            cx, y, 9f, MUTED)
    }

    // ──────────────────────────────────────────────────────────────────
    // Drawing primitives — wrap Paint / TextPaint / StaticLayout
    // ──────────────────────────────────────────────────────────────────

    private fun paint(color: Int): Paint = Paint().apply {
        this.color = color
        isAntiAlias = true
    }

    /** Center-aligned text. Honors RTL automatically for Arabic content. */
    private fun drawCenteredText(
        c: Canvas, text: String, cx: Float, baselineY: Float,
        sizePt: Float, color: Int, bold: Boolean = false
    ) {
        val tp = TextPaint().apply {
            this.color = color
            isAntiAlias = true
            textSize = sizePt * 1.0f  // Canvas uses pixels at 72dpi == pt
            typeface = if (bold) cairoBold ?: Typeface.DEFAULT_BOLD
                       else cairoRegular ?: Typeface.DEFAULT
            textAlign = Paint.Align.CENTER
        }
        c.drawText(text, cx, baselineY, tp)
    }

    /** Right-aligned text — the right edge `xRight` is anchored. */
    private fun drawTextRTL(
        c: Canvas, text: String, xRight: Float, baselineY: Float,
        sizePt: Float, color: Int, bold: Boolean = false
    ) {
        val tp = TextPaint().apply {
            this.color = color
            isAntiAlias = true
            textSize = sizePt
            typeface = if (bold) cairoBold ?: Typeface.DEFAULT_BOLD
                       else cairoRegular ?: Typeface.DEFAULT
            textAlign = Paint.Align.RIGHT
        }
        c.drawText(text, xRight, baselineY, tp)
    }

    /** Left-aligned text. Used for numeric values that should sit
     *  flush-left of their cell. */
    private fun drawTextLTR(
        c: Canvas, text: String, xLeft: Float, baselineY: Float,
        sizePt: Float, color: Int, bold: Boolean = false
    ) {
        val tp = TextPaint().apply {
            this.color = color
            isAntiAlias = true
            textSize = sizePt
            typeface = if (bold) cairoBold ?: Typeface.DEFAULT_BOLD
                       else cairoRegular ?: Typeface.DEFAULT
            textAlign = Paint.Align.LEFT
        }
        c.drawText(text, xLeft, baselineY, tp)
    }

    /** label + value, both right-anchored to xRight. */
    private fun drawRtlText(
        c: Canvas, label: String, xRight: Float, baselineY: Float,
        sizePt: Float, color: Int,
        value: String = "", valueSize: Float = 11f,
        valueColor: Int = INK, valueBold: Boolean = false
    ) {
        // For simplicity emit label+value as a single right-aligned string
        // when value is supplied; arrows/colons in the source string carry
        // the visual meaning.
        if (value.isNotEmpty()) {
            val tp = TextPaint().apply {
                this.color = color; isAntiAlias = true
                textSize = sizePt
                typeface = cairoRegular ?: Typeface.DEFAULT
                textAlign = Paint.Align.RIGHT
            }
            c.drawText(label, xRight, baselineY, tp)
            // measure label width to position value to its left
            val labelW = tp.measureText(label)
            val tpV = TextPaint().apply {
                this.color = valueColor; isAntiAlias = true
                textSize = valueSize
                typeface = if (valueBold) cairoBold ?: Typeface.DEFAULT_BOLD
                           else cairoRegular ?: Typeface.DEFAULT
                textAlign = Paint.Align.RIGHT
            }
            c.drawText(value, xRight - labelW - 4f, baselineY, tpV)
        } else {
            drawTextRTL(c, label, xRight, baselineY, sizePt, color)
        }
    }

    // ── Cairo font loading ─────────────────────────────────────────

    private fun ensureFonts() {
        if (cairoRegular != null && cairoBold != null) return
        try {
            cairoRegular = loadAssetTypeface(
                "flutter_assets/assets/fonts/Cairo-Regular.ttf")
            cairoBold = loadAssetTypeface(
                "flutter_assets/assets/fonts/Cairo-Bold.ttf")
        } catch (e: Throwable) {
            // Fall back to system fonts if Cairo asset is missing.
            cairoRegular = Typeface.DEFAULT
            cairoBold = Typeface.DEFAULT_BOLD
        }
    }

    private fun loadAssetTypeface(assetPath: String): Typeface {
        val cacheFile = File(context.cacheDir, assetPath.substringAfterLast('/'))
        if (!cacheFile.exists()) {
            context.assets.open(assetPath).use { input ->
                cacheFile.outputStream().use { output -> input.copyTo(output) }
            }
        }
        return Typeface.createFromFile(cacheFile)
    }

    /** Lazy-load the bundled logo bitmap once. Returns `null` if the
     *  asset is missing/unreadable so the renderer can fall back to a
     *  text-only header without exploding. */
    private fun ensureLogo(): Bitmap? {
        if (logoLoaded) return logoBitmap
        logoLoaded = true
        try {
            context.assets.open("flutter_assets/assets/images/logo.png")
                .use { input ->
                    logoBitmap = android.graphics.BitmapFactory.decodeStream(input)
                }
        } catch (_: Throwable) {
            logoBitmap = null
        }
        return logoBitmap
    }

    // ── helpers ────────────────────────────────────────────────────

    /**
     * Locale-safe money formatter. Earlier we used
     * `String.format("%.2f", v)` which on Arabic device locale renders
     * the decimal separator as `٫` (U+066B), so `split('.')` returns
     * a 1-element list and we hit IndexOutOfBoundsException at parts[1].
     * Fix: pin the locale to US, or compute whole/frac arithmetically.
     * We pick the latter to avoid any locale surprises with digits too
     * (Arabic locale renders `٠١٢…` instead of `0123…`).
     */
    private fun fmtMoney(v: Double): String {
        val abs = kotlin.math.abs(v)
        val whole = abs.toLong()
        val frac = kotlin.math.round((abs - whole) * 100).toInt()
        // Handle the edge case where rounding bumps frac to 100.
        val (w, f) = if (frac >= 100) (whole + 1) to 0 else whole to frac
        val wStr = w.toString()
        val sb = StringBuilder()
        for (i in wStr.indices) {
            if (i > 0 && (wStr.length - i) % 3 == 0) sb.append(',')
            sb.append(wStr[i])
        }
        val sign = if (v < 0) "-" else ""
        return if (f == 0) "$sign$sb"
               else "$sign$sb.${f.toString().padStart(2, '0')}"
    }

    private fun fmtQty(v: Double): String {
        if (v == kotlin.math.floor(v)) return v.toLong().toString()
        // Same locale-safety as fmtMoney.
        val whole = v.toLong()
        val frac = kotlin.math.round((v - whole) * 100).toInt()
        val (w, f) = if (frac >= 100) (whole + 1) to 0 else whole to frac
        return if (f == 0) w.toString()
               else "$w.${f.toString().padStart(2, '0')}"
    }

    private fun balanceLabel(balance: Double): String {
        if (balance == 0.0) return "0"
        return if (balance > 0) "${fmtMoney(balance)} عليه"
               else "${fmtMoney(-balance)} له"
    }
}
