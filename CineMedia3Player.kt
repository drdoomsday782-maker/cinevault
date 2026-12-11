// CineVault v10.9.0 — Android Phone + TV Native Media3 HDR/DV + 350MB Preload + 144Hz
// CineVault Native Android Media3 HDR/DV SurfaceView Player (Instant Preload + Deep Lookahead + 144Hz Smooth)
package com.example.cinevault

import android.app.Activity
import android.app.UiModeManager
import android.content.Context
import android.content.pm.ActivityInfo
import android.content.pm.PackageManager
import android.content.res.Configuration
import android.graphics.Color
import android.media.audiofx.LoudnessEnhancer
import android.net.Uri
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.util.TypedValue
import android.view.View
import android.view.ViewGroup
import android.widget.FrameLayout
import androidx.annotation.OptIn
import androidx.media3.common.C
import androidx.media3.common.Format
import androidx.media3.common.MediaItem
import androidx.media3.common.MimeTypes
import androidx.media3.common.PlaybackException
import androidx.media3.common.PlaybackParameters
import androidx.media3.common.Player
import androidx.media3.common.TrackSelectionOverride
import androidx.media3.common.Tracks
import androidx.media3.common.util.UnstableApi
import androidx.media3.database.StandaloneDatabaseProvider
import androidx.media3.datasource.DataSpec
import androidx.media3.datasource.DefaultDataSource
import androidx.media3.datasource.DefaultHttpDataSource
import androidx.media3.datasource.cache.CacheDataSource
import androidx.media3.datasource.cache.CacheWriter
import androidx.media3.datasource.cache.LeastRecentlyUsedCacheEvictor
import androidx.media3.datasource.cache.SimpleCache
import androidx.media3.exoplayer.DefaultLoadControl
import androidx.media3.exoplayer.DefaultRenderersFactory
import androidx.media3.exoplayer.ExoPlayer
import androidx.media3.exoplayer.SeekParameters
import androidx.media3.exoplayer.source.DefaultMediaSourceFactory
import androidx.media3.exoplayer.trackselection.DefaultTrackSelector
import androidx.media3.exoplayer.upstream.DefaultAllocator
import androidx.media3.ui.AspectRatioFrameLayout
import androidx.media3.ui.CaptionStyleCompat
import androidx.media3.ui.PlayerView
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.StandardMessageCodec
import io.flutter.plugin.platform.PlatformView
import io.flutter.plugin.platform.PlatformViewFactory
import java.io.File
import java.util.Locale
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicInteger

@OptIn(UnstableApi::class)
private object CineMedia3Cache {
    private const val MAX_CACHE_BYTES: Long = 350L * 1024L * 1024L // 350 MB LRU disk cache
    @Volatile
    private var simpleCache: SimpleCache? = null
    private val preloadExecutor = Executors.newSingleThreadExecutor()
    private val preloadGen = AtomicInteger(0)
    @Volatile
    private var activeWriter: CacheWriter? = null

    @Synchronized
    fun getCache(context: Context): SimpleCache? {
        val existing = simpleCache
        if (existing != null) return existing
        return try {
            val appCtx = context.applicationContext
            val dir = File(appCtx.cacheDir, "cinevault_media3_cache")
            if (!dir.exists()) dir.mkdirs()
            val evictor = LeastRecentlyUsedCacheEvictor(MAX_CACHE_BYTES)
            val dbProvider = StandaloneDatabaseProvider(appCtx)
            val created = SimpleCache(dir, evictor, dbProvider)
            simpleCache = created
            created
        } catch (_: Throwable) {
            null
        }
    }

    fun buildHttpFactory(headers: Map<String, String>): DefaultHttpDataSource.Factory {
        val httpFactory = DefaultHttpDataSource.Factory()
            .setAllowCrossProtocolRedirects(true)
            .setConnectTimeoutMs(12_000)
            .setReadTimeoutMs(20_000)
        val extraHeaders = HashMap<String, String>()
        var ua: String? = null
        for ((k, v) in headers) {
            if (k.equals("user-agent", ignoreCase = true)) {
                ua = v
            } else {
                extraHeaders[k] = v
            }
        }
        if (!ua.isNullOrEmpty()) {
            httpFactory.setUserAgent(ua)
        }
        if (extraHeaders.isNotEmpty()) {
            httpFactory.setDefaultRequestProperties(extraHeaders)
        }
        return httpFactory
    }

    fun buildCacheDataSourceFactory(
        context: Context,
        httpFactory: DefaultHttpDataSource.Factory
    ): CacheDataSource.Factory? {
        val cache = getCache(context) ?: return null
        return CacheDataSource.Factory()
            .setCache(cache)
            .setUpstreamDataSourceFactory(httpFactory)
            .setFlags(CacheDataSource.FLAG_IGNORE_CACHE_ON_ERROR)
    }

    fun cancelPreload() {
        preloadGen.incrementAndGet()
        try {
            activeWriter?.cancel()
        } catch (_: Throwable) {}
        activeWriter = null
    }

    fun preload(
        context: Context,
        url: String,
        headers: Map<String, String>,
        cacheKey: String,
        headBytes: Long,
        fileSize: Long
    ) {
        if (url.isEmpty() || url.startsWith("/") || url.startsWith("file://")) return
        val key = if (cacheKey.isNotEmpty()) cacheKey else url
        val myGen = preloadGen.incrementAndGet()
        try {
            activeWriter?.cancel()
        } catch (_: Throwable) {}

        val appCtx = context.applicationContext
        val safeHead = headBytes.coerceIn(1L * 1024L * 1024L, 12L * 1024L * 1024L)

        preloadExecutor.execute {
            if (myGen != preloadGen.get()) return@execute
            try {
                val httpFactory = buildHttpFactory(headers)
                val cacheFactory = buildCacheDataSourceFactory(appCtx, httpFactory) ?: return@execute
                val uri = Uri.parse(url)

                // 1. Pre-cache head chunk (container headers + first seconds of video -> instant Play!)
                val headSpec = DataSpec.Builder()
                    .setUri(uri)
                    .setKey(key)
                    .setPosition(0L)
                    .setLength(safeHead)
                    .build()
                val headWriter = CacheWriter(cacheFactory.createDataSource(), headSpec, null, null)
                activeWriter = headWriter
                if (myGen != preloadGen.get()) return@execute
                headWriter.cache()

                // 2. Pre-cache tail 512 KB (MKV Cues / MP4 trailing moov -> instant 0ms seek index!)
                if (myGen == preloadGen.get() && fileSize > safeHead + 1024L * 1024L) {
                    val tailLen = 512L * 1024L
                    val tailPos = (fileSize - tailLen).coerceAtLeast(safeHead)
                    val tailSpec = DataSpec.Builder()
                        .setUri(uri)
                        .setKey(key)
                        .setPosition(tailPos)
                        .setLength(tailLen)
                        .build()
                    val tailWriter = CacheWriter(cacheFactory.createDataSource(), tailSpec, null, null)
                    activeWriter = tailWriter
                    if (myGen != preloadGen.get()) return@execute
                    tailWriter.cache()
                }
            } catch (_: Throwable) {
                // Silent background preload: cancellation or network hiccup is harmless
            } finally {
                if (myGen == preloadGen.get()) {
                    activeWriter = null
                }
            }
        }
    }

    fun clearAll(context: Context) {
        cancelPreload()
        val appCtx = context.applicationContext
        preloadExecutor.execute {
            try {
                val cache = getCache(appCtx) ?: return@execute
                val keys = ArrayList(cache.keys)
                for (k in keys) {
                    try {
                        cache.removeResource(k)
                    } catch (_: Throwable) {}
                }
            } catch (_: Throwable) {}
        }
    }
}

object CineMedia3Plugin {
    fun register(flutterEngine: FlutterEngine, activity: Activity) {
        val messenger = flutterEngine.dartExecutor.binaryMessenger
        MethodChannel(messenger, "cinevault/media3_probe").setMethodCallHandler { call, result ->
            when (call.method) {
                "isAvailable" -> result.success(true)
                "isAndroidTv" -> {
                    val uiModeMgr = activity.getSystemService(Context.UI_MODE_SERVICE) as? UiModeManager
                    val isTvMode = uiModeMgr?.currentModeType == Configuration.UI_MODE_TYPE_TELEVISION
                    val hasLeanback = activity.packageManager.hasSystemFeature(PackageManager.FEATURE_LEANBACK)
                    result.success(isTvMode || hasLeanback)
                }
                "preload" -> {
                    val url = call.argument<String>("url") ?: ""
                    val cacheKey = call.argument<String>("cacheKey") ?: url
                    val rawHeaders = call.argument<Map<*, *>>("headers")
                    val headers = HashMap<String, String>()
                    rawHeaders?.forEach { (k, v) ->
                        if (k != null && v != null) headers[k.toString()] = v.toString()
                    }
                    val headBytes = (call.argument<Number>("headBytes")?.toLong() ?: (6L * 1024L * 1024L))
                    val fileSize = (call.argument<Number>("fileSize")?.toLong() ?: 0L)
                    CineMedia3Cache.preload(activity, url, headers, cacheKey, headBytes, fileSize)
                    result.success(true)
                }
                "cancelPreload" -> {
                    CineMedia3Cache.cancelPreload()
                    result.success(true)
                }
                "clearCache" -> {
                    CineMedia3Cache.clearAll(activity)
                    result.success(true)
                }
                else -> result.notImplemented()
            }
        }
        flutterEngine.platformViewsController.registry.registerViewFactory(
            "cinevault/media3_view",
            CineMedia3ViewFactory(messenger, activity)
        )
    }
}

private class CineMedia3ViewFactory(
    private val messenger: BinaryMessenger,
    private val activity: Activity
) : PlatformViewFactory(StandardMessageCodec.INSTANCE) {
    override fun create(context: Context?, viewId: Int, args: Any?): PlatformView {
        return CineMedia3PlatformView(context ?: activity, activity, messenger, viewId)
    }
}

@OptIn(UnstableApi::class)
private class CineMedia3PlatformView(
    private val context: Context,
    private val activity: Activity,
    messenger: BinaryMessenger,
    viewId: Int
) : PlatformView, MethodChannel.MethodCallHandler {

    private val rootLayout: FrameLayout = FrameLayout(context).apply {
        setBackgroundColor(Color.BLACK)
        isClickable = false
        isFocusable = false
        layoutParams = ViewGroup.LayoutParams(
            ViewGroup.LayoutParams.MATCH_PARENT,
            ViewGroup.LayoutParams.MATCH_PARENT
        )
    }

    private val trackSelector: DefaultTrackSelector = DefaultTrackSelector(context)
    private val exoPlayer: ExoPlayer
    private val playerView: PlayerView
    private val channel: MethodChannel = MethodChannel(messenger, "cinevault/media3_view_$viewId")
    private val mainHandler = Handler(Looper.getMainLooper())

    private var loudnessEnhancer: LoudnessEnhancer? = null
    private var currentVolumePercent: Int = 100
    private var detectedHdrTag: String = ""
    private var disposed: Boolean = false
    private var previousColorMode: Int = ActivityInfo.COLOR_MODE_DEFAULT

    // Deduplication state so we never spam Flutter over MethodChannel when unchanged
    private var lastSentPosSec: Long = -1L
    private var lastSentBufSec: Long = -1L
    private var lastSentDurMs: Long = -1L
    private var lastSentPlaying: Boolean? = null
    private var lastSentActuallyPlaying: Boolean? = null
    private var lastSentBuffering: Boolean? = null
    private var lastSentHdrTag: String? = null

    private val tickRunnable = object : Runnable {
        override fun run() {
            if (disposed) return
            emitState(force = false)
            mainHandler.postDelayed(this, 500L)
        }
    }

    init {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            try {
                previousColorMode = activity.window.colorMode
                activity.window.colorMode = ActivityInfo.COLOR_MODE_HDR
            } catch (_: Throwable) {}
        }

        val renderersFactory = DefaultRenderersFactory(context)
            .setExtensionRendererMode(DefaultRenderersFactory.EXTENSION_RENDERER_MODE_ON)
            .setEnableDecoderFallback(true)

        // Deep lookahead RAM buffer:
        // - Starts playback in 0.5s (bufferForPlaybackMs = 500)
        // - Buffers aggressively up to 5 minutes (or 48-112 MB RAM based on device heap) while internet is fast,
        //   so weak/fluctuating mobile data won't stall every few seconds!
        // - Keeps 45s back-buffer in RAM for instant 0ms -10s rewinds.
        val maxHeap = Runtime.getRuntime().maxMemory()
        val targetBufferBytes = (maxHeap / 3L)
            .coerceIn(48L * 1024L * 1024L, 112L * 1024L * 1024L)
            .toInt()

        val loadControl = DefaultLoadControl.Builder()
            .setAllocator(DefaultAllocator(true, C.DEFAULT_BUFFER_SEGMENT_SIZE))
            .setBufferDurationsMs(
                120_000, // minBufferMs (2 mins minimum forward lookahead)
                300_000, // maxBufferMs (5 mins max forward lookahead on fast internet!)
                500,     // bufferForPlaybackMs (0.5s ultra-fast start!)
                1_500    // bufferForPlaybackAfterRebufferMs (1.5s fast recovery)
            )
            .setTargetBufferBytes(targetBufferBytes)
            .setPrioritizeTimeOverSizeThresholds(false)
            .setBackBuffer(45_000, true)
            .build()

        // Keep 120Hz / 144Hz display refresh rate locked during playback!
        exoPlayer = ExoPlayer.Builder(context, renderersFactory)
            .setTrackSelector(trackSelector)
            .setLoadControl(loadControl)
            .setVideoChangeFrameRateStrategy(C.VIDEO_CHANGE_FRAME_RATE_STRATEGY_OFF)
            .build()

        // Instant nearest-keyframe seeking (eliminates 2-3s exact-frame decode stall on 4K/1080p seeks!)
        exoPlayer.setSeekParameters(SeekParameters.CLOSEST_SYNC)

        // Programmatic PlayerView defaults to SURFACE_TYPE_SURFACE_VIEW -> true hardware HDR10 / HDR10+ / DV!
        playerView = PlayerView(context).apply {
            useController = false
            keepScreenOn = true
            isClickable = false
            isFocusable = false
            setShutterBackgroundColor(Color.BLACK)
            setBackgroundColor(Color.BLACK)
            resizeMode = AspectRatioFrameLayout.RESIZE_MODE_FIT
            layoutParams = FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.MATCH_PARENT,
                FrameLayout.LayoutParams.MATCH_PARENT
            )
            player = exoPlayer
        }

        applySubStyle(26f, Color.WHITE)
        rootLayout.addView(playerView)

        exoPlayer.addListener(object : Player.Listener {
            override fun onPlaybackStateChanged(playbackState: Int) {
                if (disposed) return
                if (playbackState == Player.STATE_READY) {
                    applyVolume(currentVolumePercent)
                }
                emitState(force = true)
                if (playbackState == Player.STATE_ENDED) {
                    channel.invokeMethod("onCompleted", null)
                }
            }

            override fun onPlayWhenReadyChanged(playWhenReady: Boolean, reason: Int) {
                if (disposed) return
                emitState(force = true)
            }

            override fun onIsPlayingChanged(isPlaying: Boolean) {
                if (disposed) return
                emitState(force = true)
            }

            override fun onTracksChanged(tracks: Tracks) {
                if (disposed) return
                inspectAndEmitTracks(tracks)
                emitState(force = true)
            }

            override fun onPlayerError(error: PlaybackException) {
                if (disposed) return
                val isNetwork = error.errorCode in 2000..2999
                channel.invokeMethod(
                    "onError",
                    mapOf(
                        "message" to (error.message ?: error.errorCodeName),
                        "code" to error.errorCode,
                        "isNetwork" to isNetwork
                    )
                )
            }
        })

        channel.setMethodCallHandler(this)
        mainHandler.post(tickRunnable)
    }

    override fun getView(): View = rootLayout

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        if (disposed) {
            result.success(null)
            return
        }
        when (call.method) {
            "open" -> {
                val url = call.argument<String>("url") ?: ""
                val cacheKey = call.argument<String>("cacheKey") ?: url
                val rawHeaders = call.argument<Map<*, *>>("headers")
                val headers = HashMap<String, String>()
                rawHeaders?.forEach { (k, v) ->
                    if (k != null && v != null) headers[k.toString()] = v.toString()
                }
                val startMs = (call.argument<Number>("startMs")?.toLong() ?: 0L).coerceAtLeast(0L)
                val rate = (call.argument<Number>("rate")?.toFloat() ?: 1.0f).coerceIn(0.25f, 4.0f)
                val vol = (call.argument<Number>("volume")?.toInt() ?: 100).coerceIn(0, 200)
                val fit = call.argument<String>("fit") ?: "contain"
                val subSize = (call.argument<Number>("subSize")?.toFloat() ?: 26f)
                val subColor = (call.argument<Number>("subColor")?.toInt() ?: Color.WHITE)

                openMedia(url, cacheKey, headers, startMs, rate, vol, fit, subSize, subColor)
                result.success(true)
            }
            "playOrPause" -> {
                if (exoPlayer.playbackState == Player.STATE_ENDED) {
                    exoPlayer.seekTo(0L)
                    exoPlayer.playWhenReady = true
                } else {
                    exoPlayer.playWhenReady = !exoPlayer.playWhenReady
                }
                emitState(force = true)
                result.success(null)
            }
            "play" -> {
                exoPlayer.playWhenReady = true
                emitState(force = true)
                result.success(null)
            }
            "pause" -> {
                exoPlayer.playWhenReady = false
                emitState(force = true)
                result.success(null)
            }
            "stop" -> {
                exoPlayer.stop()
                exoPlayer.clearMediaItems()
                result.success(null)
            }
            "seek" -> {
                val posMs = (call.argument<Number>("posMs")?.toLong() ?: 0L).coerceAtLeast(0L)
                exoPlayer.seekTo(posMs)
                emitState(force = true)
                result.success(null)
            }
            "setRate" -> {
                val rate = (call.argument<Number>("rate")?.toFloat() ?: 1.0f).coerceIn(0.25f, 4.0f)
                exoPlayer.playbackParameters = PlaybackParameters(rate)
                result.success(null)
            }
            "setVolume" -> {
                val vol = (call.argument<Number>("volume")?.toInt() ?: 100).coerceIn(0, 200)
                applyVolume(vol)
                result.success(null)
            }
            "setFit" -> {
                val fit = call.argument<String>("fit") ?: "contain"
                applyFit(fit)
                result.success(null)
            }
            "setSubStyle" -> {
                val size = (call.argument<Number>("size")?.toFloat() ?: 26f)
                val color = (call.argument<Number>("color")?.toInt() ?: Color.WHITE)
                applySubStyle(size, color)
                result.success(null)
            }
            "setAudioTrack" -> {
                val id = call.argument<String>("id") ?: ""
                selectTrack(C.TRACK_TYPE_AUDIO, id)
                result.success(null)
            }
            "setSubtitleTrack" -> {
                val id = call.argument<String>("id") ?: "no"
                selectTrack(C.TRACK_TYPE_TEXT, id)
                result.success(null)
            }
            else -> result.notImplemented()
        }
    }

    private fun openMedia(
        url: String,
        cacheKey: String,
        headers: Map<String, String>,
        startMs: Long,
        rate: Float,
        vol: Int,
        fit: String,
        subSize: Float,
        subColor: Int
    ) {
        if (url.isEmpty()) return
        // Cancel background preloader immediately so active playback gets 100% bandwidth
        CineMedia3Cache.cancelPreload()

        detectedHdrTag = ""
        lastSentPosSec = -1L
        lastSentBufSec = -1L
        lastSentDurMs = -1L
        applyFit(fit)
        applySubStyle(subSize, subColor)

        val isLocal = url.startsWith("/") || url.startsWith("file://")
        val uri = if (url.startsWith("/")) Uri.fromFile(File(url)) else Uri.parse(url)

        val mediaSource = if (isLocal) {
            val localFactory = DefaultDataSource.Factory(context)
            DefaultMediaSourceFactory(localFactory).createMediaSource(MediaItem.fromUri(uri))
        } else {
            val httpFactory = CineMedia3Cache.buildHttpFactory(headers)
            val cacheFactory = CineMedia3Cache.buildCacheDataSourceFactory(context, httpFactory)
            val finalFactory = cacheFactory ?: DefaultDataSource.Factory(context, httpFactory)
            val key = if (cacheKey.isNotEmpty()) cacheKey else url
            val mediaItem = MediaItem.Builder()
                .setUri(uri)
                .setCustomCacheKey(key)
                .build()
            DefaultMediaSourceFactory(finalFactory).createMediaSource(mediaItem)
        }

        trackSelector.setParameters(
            trackSelector.buildUponParameters()
                .clearOverridesOfType(C.TRACK_TYPE_AUDIO)
                .clearOverridesOfType(C.TRACK_TYPE_TEXT)
                .setTrackTypeDisabled(C.TRACK_TYPE_TEXT, false)
        )

        exoPlayer.stop()
        exoPlayer.setMediaSource(mediaSource, if (startMs > 2000L) startMs else 0L)
        exoPlayer.playbackParameters = PlaybackParameters(rate)
        applyVolume(vol)
        exoPlayer.prepare()
        exoPlayer.playWhenReady = true
        emitState(force = true)
    }

    private fun applyFit(fit: String) {
        playerView.resizeMode = when (fit) {
            "cover" -> AspectRatioFrameLayout.RESIZE_MODE_ZOOM
            "fill" -> AspectRatioFrameLayout.RESIZE_MODE_FILL
            else -> AspectRatioFrameLayout.RESIZE_MODE_FIT
        }
    }

    private fun applySubStyle(sizeSp: Float, fgColor: Int) {
        playerView.subtitleView?.let { sv ->
            sv.setFixedTextSize(TypedValue.COMPLEX_UNIT_SP, sizeSp)
            sv.setStyle(
                CaptionStyleCompat(
                    fgColor,
                    Color.argb(136, 0, 0, 0),
                    Color.TRANSPARENT,
                    CaptionStyleCompat.EDGE_TYPE_OUTLINE,
                    Color.BLACK,
                    null
                )
            )
            sv.setBottomPaddingFraction(0.06f)
        }
    }

    private fun applyVolume(percent: Int) {
        currentVolumePercent = percent.coerceIn(0, 200)
        val baseVol = (currentVolumePercent.coerceAtMost(100)) / 100f
        exoPlayer.volume = baseVol
        try {
            val sessionId = exoPlayer.audioSessionId
            if (currentVolumePercent > 100 && sessionId != C.AUDIO_SESSION_ID_UNSET && sessionId != 0) {
                if (loudnessEnhancer == null) {
                    loudnessEnhancer = LoudnessEnhancer(sessionId)
                }
                val gainMb = ((currentVolumePercent - 100) * 12).coerceIn(0, 1200)
                loudnessEnhancer?.setTargetGain(gainMb)
                loudnessEnhancer?.enabled = true
            } else {
                loudnessEnhancer?.enabled = false
            }
        } catch (_: Throwable) {}
    }

    private fun selectTrack(trackType: Int, id: String) {
        if (trackType == C.TRACK_TYPE_TEXT && (id == "no" || id.isEmpty())) {
            trackSelector.setParameters(
                trackSelector.buildUponParameters()
                    .setTrackTypeDisabled(C.TRACK_TYPE_TEXT, true)
                    .clearOverridesOfType(C.TRACK_TYPE_TEXT)
            )
            return
        }
        val parts = id.split(":")
        if (parts.size != 2) return
        val gIdx = parts[0].toIntOrNull() ?: return
        val tIdx = parts[1].toIntOrNull() ?: return
        val groups = exoPlayer.currentTracks.groups
        if (gIdx < 0 || gIdx >= groups.size) return
        val group = groups[gIdx]
        if (group.type != trackType || tIdx < 0 || tIdx >= group.length) return
        trackSelector.setParameters(
            trackSelector.buildUponParameters()
                .setTrackTypeDisabled(trackType, false)
                .clearOverridesOfType(trackType)
                .addOverride(TrackSelectionOverride(group.mediaTrackGroup, tIdx))
        )
    }

    private fun formatTrackLabel(fmt: Format, index: Int, isAudio: Boolean): String {
        val parts = ArrayList<String>()
        val label = fmt.label?.trim().orEmpty()
        val langCode = fmt.language?.trim().orEmpty()
        if (label.isNotEmpty()) {
            parts.add(label)
        } else if (langCode.isNotEmpty() && !langCode.equals("und", ignoreCase = true)) {
            val display = try {
                Locale(langCode).displayLanguage
            } catch (_: Throwable) {
                langCode.uppercase(Locale.US)
            }
            parts.add(if (display.isNotEmpty()) display else langCode.uppercase(Locale.US))
        } else {
            parts.add(if (isAudio) "Audio ${index + 1}" else "Subtitle ${index + 1}")
        }

        if (isAudio) {
            val mime = fmt.sampleMimeType.orEmpty().lowercase(Locale.US)
            val codec = when {
                mime.contains("eac3-joc") -> "Atmos"
                mime.contains("eac3") -> "DD+"
                mime.contains("ac3") -> "DD"
                mime.contains("truehd") -> "TrueHD"
                mime.contains("dts") -> "DTS"
                mime.contains("opus") -> "Opus"
                mime.contains("flac") -> "FLAC"
                mime.contains("mp4a") || mime.contains("aac") -> "AAC"
                else -> ""
            }
            val ch = when (fmt.channelCount) {
                8 -> "7.1"
                6 -> "5.1"
                2 -> "2.0"
                1 -> "1.0"
                else -> ""
            }
            val meta = listOf(codec, ch).filter { it.isNotEmpty() }.joinToString(" ")
            if (meta.isNotEmpty()) parts.add(meta)
        }
        return parts.joinToString(" • ")
    }

    private fun inspectAndEmitTracks(tracks: Tracks) {
        var nextHdr = ""
        val audioList = ArrayList<Map<String, String>>()
        val subList = ArrayList<Map<String, String>>()
        subList.add(mapOf("id" to "no", "title" to "Off", "language" to ""))

        var selectedAudioId = ""
        var selectedSubId = "no"
        var hasAnyAudioTrack = false
        var hasSupportedAudio = false
        var hasAnyVideoTrack = false
        var hasSupportedVideo = false

        val groups = tracks.groups
        for (gIdx in 0 until groups.size) {
            val group = groups[gIdx]
            when (group.type) {
                C.TRACK_TYPE_VIDEO -> {
                    hasAnyVideoTrack = true
                    if (group.isSupported) hasSupportedVideo = true
                    for (tIdx in 0 until group.length) {
                        if (group.isTrackSelected(tIdx)) {
                            val fmt = group.getTrackFormat(tIdx)
                            val mime = fmt.sampleMimeType.orEmpty()
                            val transfer = fmt.colorInfo?.colorTransfer ?: Format.NO_VALUE
                            nextHdr = when {
                                mime == MimeTypes.VIDEO_DOLBY_VISION -> "DV"
                                transfer == C.COLOR_TRANSFER_ST2084 -> "HDR10"
                                transfer == C.COLOR_TRANSFER_HLG -> "HLG"
                                else -> ""
                            }
                        }
                    }
                }
                C.TRACK_TYPE_AUDIO -> {
                    hasAnyAudioTrack = true
                    if (group.isSupported) hasSupportedAudio = true
                    for (tIdx in 0 until group.length) {
                        val fmt = group.getTrackFormat(tIdx)
                        val id = "$gIdx:$tIdx"
                        audioList.add(
                            mapOf(
                                "id" to id,
                                "title" to formatTrackLabel(fmt, audioList.size, true),
                                "language" to (fmt.language ?: "")
                            )
                        )
                        if (group.isTrackSelected(tIdx)) {
                            selectedAudioId = id
                        }
                    }
                }
                C.TRACK_TYPE_TEXT -> {
                    for (tIdx in 0 until group.length) {
                        val fmt = group.getTrackFormat(tIdx)
                        val id = "$gIdx:$tIdx"
                        subList.add(
                            mapOf(
                                "id" to id,
                                "title" to formatTrackLabel(fmt, subList.size - 1, false),
                                "language" to (fmt.language ?: "")
                            )
                        )
                        if (group.isTrackSelected(tIdx)) {
                            selectedSubId = id
                        }
                    }
                }
            }
        }

        detectedHdrTag = nextHdr
        val unsupportedAudio = hasAnyAudioTrack && !hasSupportedAudio
        val unsupportedVideo = hasAnyVideoTrack && !hasSupportedVideo

        channel.invokeMethod(
            "onTracks",
            mapOf(
                "audio" to audioList,
                "subtitle" to subList,
                "selectedAudioId" to selectedAudioId,
                "selectedSubtitleId" to selectedSubId,
                "hdrTag" to detectedHdrTag,
                "unsupportedAudio" to unsupportedAudio,
                "unsupportedVideo" to unsupportedVideo
            )
        )
    }

    private fun emitState(force: Boolean) {
        if (disposed) return
        val dur = exoPlayer.duration
        val durMs = if (dur == C.TIME_UNSET || dur < 0L) 0L else dur
        val posMs = exoPlayer.currentPosition.coerceAtLeast(0L)
        val bufMs = exoPlayer.bufferedPosition.coerceAtLeast(posMs)
        val posSec = posMs / 1000L
        val bufSec = bufMs / 1000L
        val state = exoPlayer.playbackState
        val buffering = state == Player.STATE_BUFFERING
        val playing = exoPlayer.playWhenReady && state != Player.STATE_ENDED
        val actuallyPlaying = exoPlayer.isPlaying

        if (!force &&
            posSec == lastSentPosSec &&
            bufSec == lastSentBufSec &&
            durMs == lastSentDurMs &&
            playing == lastSentPlaying &&
            actuallyPlaying == lastSentActuallyPlaying &&
            buffering == lastSentBuffering &&
            detectedHdrTag == lastSentHdrTag
        ) {
            return
        }

        lastSentPosSec = posSec
        lastSentBufSec = bufSec
        lastSentDurMs = durMs
        lastSentPlaying = playing
        lastSentActuallyPlaying = actuallyPlaying
        lastSentBuffering = buffering
        lastSentHdrTag = detectedHdrTag

        channel.invokeMethod(
            "onState",
            mapOf(
                "posMs" to posMs,
                "bufferedMs" to bufMs,
                "durMs" to durMs,
                "playing" to playing,
                "actuallyPlaying" to actuallyPlaying,
                "buffering" to buffering,
                "hdrTag" to detectedHdrTag
            )
        )
    }

    override fun dispose() {
        if (disposed) return
        disposed = true
        mainHandler.removeCallbacks(tickRunnable)
        channel.setMethodCallHandler(null)
        try {
            loudnessEnhancer?.release()
        } catch (_: Throwable) {}
        loudnessEnhancer = null
        try {
            playerView.player = null
            exoPlayer.release()
        } catch (_: Throwable) {}
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            try {
                activity.window.colorMode = previousColorMode
            } catch (_: Throwable) {}
        }
    }
}
