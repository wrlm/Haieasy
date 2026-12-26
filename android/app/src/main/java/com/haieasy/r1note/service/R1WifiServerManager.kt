package com.haieasy.r1note.service

import android.content.Context
import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
import android.net.NetworkRequest
import android.net.wifi.WifiNetworkSpecifier
import android.os.Build
import com.haieasy.r1note.protocol.R1Constants
import com.haieasy.r1note.protocol.R1Formatters
import com.haieasy.r1note.protocol.R1Protocol
import com.haieasy.r1note.protocol.R1RemoteFile
import com.haieasy.r1note.protocol.R1WifiFrame
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch
import kotlinx.coroutines.withTimeoutOrNull
import org.json.JSONArray
import org.json.JSONObject
import java.io.BufferedInputStream
import java.io.ByteArrayOutputStream
import java.io.File
import java.io.InputStream
import java.io.OutputStream
import java.io.RandomAccessFile
import java.net.Inet4Address
import java.net.NetworkInterface
import java.net.ServerSocket
import java.net.Socket
import java.security.MessageDigest
import java.util.Base64
import java.util.Locale
import kotlin.math.roundToInt

/** O(1) 区间覆盖追踪器（用于磁盘流式大文件下载与持久化断点续传） */
private class WifiIntervalTracker(val totalSize: Int, initialIntervals: List<Pair<Int, Int>> = emptyList()) {
    private val intervals = mutableListOf<Pair<Int, Int>>()
    var uniqueBytes: Int = 0
        private set

    init {
        initialIntervals.forEach { (s, e) -> add(s, e) }
    }

    fun add(rawStart: Int, rawEnd: Int): Int {
        val s = maxOf(0, rawStart)
        val e = minOf(totalSize, rawEnd)
        if (s >= e) return 0

        val last = intervals.lastOrNull()
        if (last == null) {
            intervals.add(s to e)
            val delta = e - s
            uniqueBytes += delta
            return delta
        }
        if (s == last.second) {
            intervals[intervals.lastIndex] = last.first to e
            val delta = e - s
            uniqueBytes += delta
            return delta
        }
        if (s > last.second) {
            intervals.add(s to e)
            val delta = e - s
            uniqueBytes += delta
            return delta
        }

        val merged = ArrayList<Pair<Int, Int>>(intervals.size + 1)
        var ns = s
        var ne = e
        var inserted = false
        for (iv in intervals) {
            when {
                iv.second < ns -> merged.add(iv)
                iv.first > ne -> {
                    if (!inserted) {
                        merged.add(ns to ne)
                        inserted = true
                    }
                    merged.add(iv)
                }
                else -> {
                    ns = minOf(ns, iv.first)
                    ne = maxOf(ne, iv.second)
                }
            }
        }
        if (!inserted) merged.add(ns to ne)
        val oldUnique = uniqueBytes
        val newUnique = merged.sumOf { it.second - it.first }
        intervals.clear()
        intervals.addAll(merged)
        uniqueBytes = newUnique
        return maxOf(0, newUnique - oldUnique)
    }

    fun firstMissingOffset(): Int? {
        if (totalSize <= 0) return null
        val first = intervals.firstOrNull() ?: return 0
        if (first.first > 0) return 0
        if (first.second < totalSize) return first.second
        return null
    }

    val isComplete: Boolean get() = uniqueBytes >= totalSize && firstMissingOffset() == null

    fun toJsonArray(): JSONArray {
        val arr = JSONArray()
        intervals.forEach { (s, e) -> arr.put(JSONArray().put(s).put(e)) }
        return arr
    }
}

/** 磁盘流式下载会话（免 128MB+ 堆分配，支持跨断连断点续传） */
private class WifiDiskDownloadSession(
    val sessionId: Int,
    val totalSize: Int,
    partialsDir: File,
) {
    val partFile = File(partialsDir, "r1_part_$sessionId.part")
    val metaFile = File(partialsDir, "r1_part_$sessionId.meta.json")
    val tracker: WifiIntervalTracker
    val raf: RandomAccessFile
    val initialResumedBytes: Int
    val startedMs: Long = System.currentTimeMillis()
    @Volatile var lastPacketMs: Long = startedMs
    @Volatile var lastUiPushMs: Long = 0L
    private var lastMetaFlushBytes: Int
    private val ioLock = Any()

    init {
        partialsDir.mkdirs()
        val restored = mutableListOf<Pair<Int, Int>>()
        if (partFile.exists() && metaFile.exists()) {
            runCatching {
                val obj = JSONObject(metaFile.readText(Charsets.UTF_8))
                val diskSize = partFile.length()
                if (obj.optInt("sessionId") == sessionId &&
                    obj.optInt("totalSize") == totalSize &&
                    diskSize <= totalSize.toLong()
                ) {
                    val arr = obj.optJSONArray("intervals")
                    if (arr != null) {
                        for (i in 0 until arr.length()) {
                            val pair = arr.optJSONArray(i) ?: continue
                            if (pair.length() == 2) {
                                val s = pair.optInt(0, -1)
                                val e = pair.optInt(1, -1)
                                if (s >= 0 && e > s && e.toLong() <= diskSize) {
                                    restored.add(s to e)
                                }
                            }
                        }
                    }
                }
            }
        }
        if (restored.isEmpty()) {
            partFile.delete()
            metaFile.delete()
        }
        tracker = WifiIntervalTracker(totalSize, restored)
        initialResumedBytes = tracker.uniqueBytes
        lastMetaFlushBytes = initialResumedBytes
        raf = RandomAccessFile(partFile, "rw")
    }

    fun writeChunk(offset: Int, data: ByteArray, length: Int): Triple<Int, Int, Boolean> = synchronized(ioLock) {
        val end = minOf(offset + length, totalSize)
        if (offset < 0 || offset >= end) {
            return@synchronized Triple(tracker.uniqueBytes, 0, tracker.isComplete)
        }
        val n = end - offset
        raf.seek(offset.toLong())
        raf.write(data, 0, n)
        val added = tracker.add(offset, end)
        lastPacketMs = System.currentTimeMillis()
        if (tracker.uniqueBytes - lastMetaFlushBytes >= 1_048_576) {
            flushMetaLocked()
        }
        Triple(tracker.uniqueBytes, added, tracker.isComplete)
    }

    fun uniqueBytes(): Int = synchronized(ioLock) { tracker.uniqueBytes }
    fun firstMissingOffset(): Int? = synchronized(ioLock) { tracker.firstMissingOffset() }
    fun isComplete(): Boolean = synchronized(ioLock) { tracker.isComplete }

    fun flushMeta() = synchronized(ioLock) { flushMetaLocked() }

    private fun flushMetaLocked() {
        lastMetaFlushBytes = tracker.uniqueBytes
        runCatching {
            val obj = JSONObject()
                .put("sessionId", sessionId)
                .put("totalSize", totalSize)
                .put("intervals", tracker.toJsonArray())
                .put("updatedAt", System.currentTimeMillis() / 1000L)
            metaFile.writeText(obj.toString(), Charsets.UTF_8)
        }
    }

    fun close() = synchronized(ioLock) {
        flushMetaLocked()
        runCatching { raf.fd.sync() }
        runCatching { raf.close() }
    }

    fun removeMeta() {
        runCatching { metaFile.delete() }
    }
}

data class WifiUiState(
    val isListening: Boolean = false,
    val isJoiningHotspot: Boolean = false,
    val isHotspotJoined: Boolean = false,
    val isClientConnected: Boolean = false,
    val isAuthenticated: Boolean = false,
    val peerDescription: String = "",
    val remoteFiles: List<R1RemoteFile> = emptyList(),
    val isLoadingFiles: Boolean = false,
    val downloadingSessionId: Int? = null,
    val downloadReceived: Int = 0,
    val downloadTotal: Int = 0,
    val downloadSpeedKBps: Double = 0.0,
    val statusBanner: String? = null,
)

/**
 * 原生 Android Wi-Fi 热点高速传输通道：
 * 1. Android 10+ 支持 WifiNetworkSpecifier 一键弹窗自动加入 R1 热点并绑定网络；
 * 2. 纯标准库 RFC 6455 WebSocket Server (TCP 8081)，适配实机 cmder=2 {"Status":1} 与 "client ping" 心跳。
 */
class R1WifiServerManager(
    private val context: Context,
    private val audioStorage: AudioPlayerManager,
) {
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
    private val cm = context.getSystemService(Context.CONNECTIVITY_SERVICE) as ConnectivityManager

    private val _state = MutableStateFlow(WifiUiState())
    val state: StateFlow<WifiUiState> = _state.asStateFlow()

    var onLog: ((String, R1LogEntry.Level) -> Unit)? = null
    var onFileSaved: ((File) -> Unit)? = null

    private var currentRawToken: String = R1Constants.DEFAULT_RAW_TOKEN
    private var currentDirectToken: Boolean = false

    private var serverSocket: ServerSocket? = null
    private var clientSocket: Socket? = null
    private var clientOut: OutputStream? = null
    private val writeLock = Any()

    private var wifiNetworkCallback: ConnectivityManager.NetworkCallback? = null

    private var lastAuthSentMs: Long = 0L
    private var authReplyCount: Int = 0

    private var listDeferred: CompletableDeferred<Pair<Int, List<R1RemoteFile>>>? = null
    private var deleteDeferred: CompletableDeferred<Boolean>? = null
    private var stopDeferred: CompletableDeferred<Unit>? = null

    @Volatile private var downloadCancelled = false
    @Volatile var lastDownloadCancelled = false
        private set

    @Volatile private var dlSession: WifiDiskDownloadSession? = null
    private var dlFinishDeferred: CompletableDeferred<Unit>? = null
    @Volatile private var dlErrorMsg: String? = null

    private fun partialsDir(): File = File(context.cacheDir, "r1_wifi_partials").apply { mkdirs() }

    private fun cleanupExpiredPartials(maxAgeMs: Long = 7L * 86_400_000L) {
        val cutoff = System.currentTimeMillis() - maxAgeMs
        partialsDir().listFiles()?.forEach { f ->
            if (f.lastModified() < cutoff) runCatching { f.delete() }
        }
    }

    /** Android 10+ 一键弹窗自动连入录音卡 Wi-Fi 热点并启动 8081 服务 */
    fun joinHotspotAndStartServer(ssid: String, password: String, rawToken: String, useDirectToken: Boolean) {
        startServer(rawToken, useDirectToken)
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q) {
            _state.update { it.copy(statusBanner = "请手动前往系统 Wi-Fi 连接「$ssid」，连上后自动高速传输") }
            return
        }
        releaseHotspotBinding()
        _state.update { it.copy(isJoiningHotspot = true, statusBanner = "正在请求系统自动加入热点「$ssid」...") }
        onLog?.invoke("[Wi-Fi] 请求系统自动加入热点 SSID=$ssid...", R1LogEntry.Level.INFO)

        val specifier = WifiNetworkSpecifier.Builder()
            .setSsid(ssid)
            .setWpa2Passphrase(password)
            .build()

        val request = NetworkRequest.Builder()
            .addTransportType(NetworkCapabilities.TRANSPORT_WIFI)
            .removeCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)
            .setNetworkSpecifier(specifier)
            .build()

        val cb = object : ConnectivityManager.NetworkCallback() {
            override fun onAvailable(network: Network) {
                cm.bindProcessToNetwork(network)
                _state.update {
                    it.copy(
                        isJoiningHotspot = false,
                        isHotspotJoined = true,
                        statusBanner = "已连上录音卡热点，等待设备接入 8081...",
                    )
                }
                onLog?.invoke("[Wi-Fi] 已自动加入热点并绑定网络，等待录音卡反连 8081...", R1LogEntry.Level.SUCCESS)
            }

            override fun onUnavailable() {
                _state.update {
                    it.copy(
                        isJoiningHotspot = false,
                        isHotspotJoined = false,
                        statusBanner = "未完成自动连接，可手动在系统 Wi-Fi 中连接「$ssid」",
                    )
                }
                onLog?.invoke("[Wi-Fi] 自动加入热点未完成或被取消", R1LogEntry.Level.WARNING)
            }

            override fun onLost(network: Network) {
                cm.bindProcessToNetwork(null)
                _state.update { it.copy(isHotspotJoined = false) }
                onLog?.invoke("[Wi-Fi] 热点网络已断开", R1LogEntry.Level.WARNING)
            }
        }
        wifiNetworkCallback = cb
        runCatching { cm.requestNetwork(request, cb) }.onFailure { err ->
            _state.update { it.copy(isJoiningHotspot = false, statusBanner = "请求热点失败：${err.message}") }
            onLog?.invoke("[Wi-Fi] 请求热点失败：${err.message}", R1LogEntry.Level.ERROR)
        }
    }

    fun startServer(rawToken: String, useDirectToken: Boolean) {
        currentRawToken = rawToken
        currentDirectToken = useDirectToken
        if (serverSocket != null && !serverSocket!!.isClosed) {
            return
        }
        scope.launch {
            try {
                val ss = ServerSocket(R1Constants.WIFI_PORT).apply { reuseAddress = true }
                serverSocket = ss
                _state.update {
                    it.copy(
                        isListening = true,
                        statusBanner = "已监听 TCP ${R1Constants.WIFI_PORT}，等待录音卡接入...",
                    )
                }
                onLog?.invoke("[Wi-Fi] WebSocket 服务已启动，监听端口 ${R1Constants.WIFI_PORT}", R1LogEntry.Level.SUCCESS)

                while (!ss.isClosed) {
                    val sock = try {
                        ss.accept()
                    } catch (_: Exception) {
                        break
                    }
                    handleClientConnection(sock)
                }
            } catch (e: Exception) {
                onLog?.invoke("[Wi-Fi] 启动 8081 端口失败：${e.message}", R1LogEntry.Level.ERROR)
                _state.update { it.copy(isListening = false, statusBanner = "端口监听失败：${e.message}") }
            }
        }
    }

    fun stopServer() {
        releaseHotspotBinding()
        runCatching { clientSocket?.close() }
        clientSocket = null
        clientOut = null
        runCatching { serverSocket?.close() }
        serverSocket = null
        dlFinishDeferred?.complete(Unit)
        dlFinishDeferred = null
        _state.update {
            WifiUiState()
        }
        onLog?.invoke("[Wi-Fi] 已停止 Wi-Fi 高速传输服务", R1LogEntry.Level.INFO)
    }

    private fun releaseHotspotBinding() {
        runCatching { cm.bindProcessToNetwork(null) }
        wifiNetworkCallback?.let { cb ->
            runCatching { cm.unregisterNetworkCallback(cb) }
        }
        wifiNetworkCallback = null
    }

    suspend fun closeDeviceHotspotAndStop() {
        if (_state.value.isAuthenticated) {
            stopDeferred = CompletableDeferred()
            sendBinaryFrame(4, JSONObject().put("status", 1))
            withTimeoutOrNull(2000) { stopDeferred?.await() }
            stopDeferred = null
        }
        stopServer()
    }

    // MARK: - 业务请求

    suspend fun refreshFileList() {
        if (!_state.value.isAuthenticated) return
        _state.update { it.copy(isLoadingFiles = true) }
        try {
            val bySid = linkedMapOf<Int, R1RemoteFile>()
            var start = 0
            for (round in 0 until 32) {
                val page = requestFileListPage(start) ?: break
                val (totalCount, items) = page
                items.forEach { bySid[it.sessionId] = it }
                if (bySid.size >= totalCount || items.isEmpty()) break
                start = bySid.size
            }
            val sorted = bySid.values.sortedByDescending { it.sessionId }
            _state.update { it.copy(remoteFiles = sorted) }
            onLog?.invoke("[Wi-Fi] 读取到 ${sorted.size} 个录音文件", R1LogEntry.Level.SUCCESS)
        } finally {
            _state.update { it.copy(isLoadingFiles = false) }
        }
    }

    private suspend fun requestFileListPage(start: Int): Pair<Int, List<R1RemoteFile>>? {
        val def = CompletableDeferred<Pair<Int, List<R1RemoteFile>>>()
        listDeferred = def
        sendBinaryFrame(11, JSONObject().put("uid", 0).put("start", start).put("single", 0))
        val res = withTimeoutOrNull(6000) { def.await() }
        if (listDeferred === def) listDeferred = null
        return res
    }

    suspend fun downloadFile(file: R1RemoteFile): File? {
        if (!_state.value.isAuthenticated || file.fileSize <= 0L) return null
        val total = file.fileSize.toInt()
        downloadCancelled = false
        lastDownloadCancelled = false
        dlErrorMsg = null
        cleanupExpiredPartials()

        val sess = runCatching { WifiDiskDownloadSession(file.sessionId, total, partialsDir()) }.getOrElse { err ->
            onLog?.invoke("[Wi-Fi] 创建下载缓存失败：${err.message}", R1LogEntry.Level.ERROR)
            return null
        }
        dlSession = sess
        val resumedBytes = sess.initialResumedBytes

        _state.update {
            it.copy(
                downloadingSessionId = file.sessionId,
                downloadReceived = resumedBytes,
                downloadTotal = total,
                downloadSpeedKBps = 0.0,
            )
        }
        if (resumedBytes > 0) {
            onLog?.invoke(
                "[Wi-Fi] 检测到断点缓存（已收 ${R1Formatters.formatBytes(resumedBytes.toLong())} / ${R1Formatters.formatBytes(file.fileSize)}），自动续传 ${file.shortTitle}...",
                R1LogEntry.Level.INFO,
            )
        } else {
            onLog?.invoke("[Wi-Fi] 开始高速下载 ${file.shortTitle} (${R1Formatters.formatBytes(file.fileSize)})...", R1LogEntry.Level.INFO)
        }

        val maxConsecutiveStalls = 6
        val stallTimeoutMs = 8_000L
        var consecutiveStalls = 0

        try {
            while (!downloadCancelled && _state.value.isAuthenticated && dlErrorMsg == null) {
                val startOffset = sess.firstMissingOffset() ?: break
                val bytesBeforeRound = sess.uniqueBytes()
                val def = CompletableDeferred<Unit>()
                dlFinishDeferred = def
                sess.lastPacketMs = System.currentTimeMillis()
                sendBinaryFrame(
                    12,
                    JSONObject()
                        .put("session", file.sessionId)
                        .put("scene", 0)
                        .put("start", startOffset)
                        .put("end", total),
                )

                val monitorJob = scope.launch {
                    while (!def.isCompleted) {
                        delay(300)
                        if (downloadCancelled) {
                            sendBinaryFrame(9, JSONObject().put("session", file.sessionId).put("scene", 0))
                            def.complete(Unit)
                            break
                        }
                        if (!_state.value.isAuthenticated) {
                            dlErrorMsg = "Wi-Fi 连接已断开"
                            def.complete(Unit)
                            break
                        }
                        if (System.currentTimeMillis() - sess.lastPacketMs > stallTimeoutMs) {
                            def.complete(Unit)
                            break
                        }
                    }
                }
                def.await()
                monitorJob.cancel()
                if (dlFinishDeferred === def) dlFinishDeferred = null

                sess.flushMeta()
                if (downloadCancelled || dlErrorMsg != null || sess.isComplete()) break
                if (!_state.value.isAuthenticated) {
                    dlErrorMsg = "Wi-Fi 连接已断开"
                    break
                }

                val afterBytes = sess.uniqueBytes()
                if (afterBytes > bytesBeforeRound) {
                    consecutiveStalls = 0
                } else {
                    consecutiveStalls++
                }
                if (consecutiveStalls > maxConsecutiveStalls) {
                    dlErrorMsg = "连续 $maxConsecutiveStalls 次续传无响应"
                    break
                }
                val nextOffset = sess.firstMissingOffset() ?: break
                onLog?.invoke(
                    "[Wi-Fi] 接收停顿，发送 cmder=9 从偏移 $nextOffset（已收 ${R1Formatters.formatBytes(afterBytes.toLong())}）续传 (${maxOf(1, consecutiveStalls)}/$maxConsecutiveStalls)...",
                    R1LogEntry.Level.WARNING,
                )
                sendBinaryFrame(9, JSONObject().put("session", file.sessionId).put("scene", 0))
                delay(500)
            }

            sess.close()
            val finalBytes = sess.uniqueBytes()

            if (downloadCancelled) {
                onLog?.invoke(
                    "[Wi-Fi] 下载已暂停（已缓存 ${R1Formatters.formatBytes(finalBytes.toLong())} / ${R1Formatters.formatBytes(file.fileSize)}，再次点击可断点续传）",
                    R1LogEntry.Level.WARNING,
                )
                return null
            }

            val elapsed = maxOf(0.05, (System.currentTimeMillis() - sess.startedMs) / 1000.0)
            val newlyReceived = maxOf(0, finalBytes - resumedBytes)
            val speed = newlyReceived / elapsed / 1024.0

            // 绝不将缺失字节的残缺文件当“下载完成”保存，保留 .part 断点供下次续传
            if (!sess.isComplete()) {
                val missing = maxOf(0, total - finalBytes)
                val reason = dlErrorMsg ?: "接收中断"
                val pct = ((finalBytes.toDouble() / maxOf(1, total).toDouble()) * 100.0).roundToInt()
                onLog?.invoke(
                    "[Wi-Fi] 传输中断未完成（$reason）：已缓存 ${R1Formatters.formatBytes(finalBytes.toLong())} / ${R1Formatters.formatBytes(file.fileSize)}（$pct%），缺失 $missing B；重新点击下载将自动断点续传",
                    R1LogEntry.Level.ERROR,
                )
                _state.update { it.copy(statusBanner = "传输中断（已缓存 $pct%），重新点击下载将自动断点续传") }
                return null
            }

            sess.removeMeta()
            val saved = audioStorage.saveRecordingFile(sess.partFile, file.suggestedFilenameBase)
            onLog?.invoke(
                String.format(Locale.US, "[Wi-Fi] 下载完成：%s (%.1fs, %.1f KB/s, 完整校验 0B 缺失)", saved.name, elapsed, speed),
                R1LogEntry.Level.SUCCESS,
            )
            _state.update { it.copy(statusBanner = String.format(Locale.US, "Wi-Fi 下载完成 (%.0f KB/s)", speed)) }
            onFileSaved?.invoke(saved)
            return saved
        } finally {
            runCatching { sess.close() }
            if (dlSession === sess) dlSession = null
            dlFinishDeferred = null
            _state.update { it.copy(downloadingSessionId = null) }
        }
    }

    fun cancelDownload() {
        downloadCancelled = true
        lastDownloadCancelled = true
    }

    private suspend fun sendDeleteSingle(file: R1RemoteFile): Boolean {
        if (!_state.value.isAuthenticated) return false
        val def = CompletableDeferred<Boolean>()
        deleteDeferred = def
        sendBinaryFrame(14, JSONObject().put("session", file.sessionId).put("scene", 0))
        val ok = withTimeoutOrNull(4000) { def.await() } ?: false
        if (deleteDeferred === def) deleteDeferred = null
        if (ok) {
            _state.update { s -> s.copy(remoteFiles = s.remoteFiles.filterNot { it.sessionId == file.sessionId }) }
        }
        onLog?.invoke(
            if (ok) "[Wi-Fi] 删除已确认 (session=${file.sessionId})" else "[Wi-Fi] 未收到删除确认，刷新核实",
            if (ok) R1LogEntry.Level.SUCCESS else R1LogEntry.Level.WARNING,
        )
        return ok
    }

    suspend fun deleteRemoteFile(file: R1RemoteFile) {
        if (!_state.value.isAuthenticated) return
        sendDeleteSingle(file)
        delay(200)
        refreshFileList()
    }

    suspend fun deleteRemoteFiles(files: List<R1RemoteFile>, onProgress: (Int, Int) -> Unit = { _, _ -> }): Int {
        if (!_state.value.isAuthenticated || files.isEmpty()) return 0
        var deleted = 0
        files.forEachIndexed { idx, file ->
            if (!_state.value.isAuthenticated) return@forEachIndexed
            onProgress(idx + 1, files.size)
            if (sendDeleteSingle(file)) deleted++
            if (idx + 1 < files.size) delay(150)
        }
        delay(200)
        refreshFileList()
        return deleted
    }

    // MARK: - 原生 RFC 6455 WebSocket 服务端实现（零外部依赖）

    private fun handleClientConnection(sock: Socket) {
        runCatching { clientSocket?.close() }
        clientSocket = sock
        lastAuthSentMs = 0L
        authReplyCount = 0
        val peer = "${sock.inetAddress.hostAddress}:${sock.port}"
        _state.update {
            it.copy(
                isClientConnected = true,
                isAuthenticated = false,
                peerDescription = peer,
            )
        }
        onLog?.invoke("[Wi-Fi] 录音卡已接入 TCP ($peer)，执行 WebSocket 握手...", R1LogEntry.Level.INFO)

        scope.launch {
            try {
                sock.tcpNoDelay = true
                val input = BufferedInputStream(sock.getInputStream(), 65536)
                val output = sock.getOutputStream()
                clientOut = output

                if (!performWebSocketHandshake(input, output)) {
                    onLog?.invoke("[Wi-Fi] WebSocket HTTP 升级握手失败", R1LogEntry.Level.ERROR)
                    sock.close()
                    return@launch
                }
                onLog?.invoke("[Wi-Fi] WebSocket 升级成功，等待设备鉴权帧...", R1LogEntry.Level.SUCCESS)

                var fragOpcode = -1
                val fragBuf = ByteArrayOutputStream()

                while (!sock.isClosed && clientSocket === sock) {
                    val b0 = input.read()
                    if (b0 < 0) break
                    val b1 = input.read()
                    if (b1 < 0) break

                    val fin = (b0 and 0x80) != 0
                    val opcode = b0 and 0x0F
                    val masked = (b1 and 0x80) != 0
                    var payloadLen = (b1 and 0x7F).toLong()

                    if (payloadLen == 126L) {
                        val h = input.read()
                        val l = input.read()
                        if (h < 0 || l < 0) break
                        payloadLen = ((h shl 8) or l).toLong()
                    } else if (payloadLen == 127L) {
                        var len64 = 0L
                        for (i in 0 until 8) {
                            val x = input.read()
                            if (x < 0) break
                            len64 = (len64 shl 8) or x.toLong()
                        }
                        payloadLen = len64
                    }
                    if (payloadLen < 0 || payloadLen > 8L * 1024 * 1024) break

                    val maskKey = if (masked) readExact(input, 4) ?: break else null
                    val payload = if (payloadLen > 0) readExact(input, payloadLen.toInt()) ?: break else ByteArray(0)
                    if (maskKey != null) {
                        for (i in payload.indices) {
                            payload[i] = (payload[i].toInt() xor maskKey[i % 4].toInt()).toByte()
                        }
                    }

                    when (opcode) {
                        0x08 -> break // Close
                        0x09 -> sendRawWsFrame(0x0A, payload) // Ping -> Pong
                        0x0A -> Unit // Pong
                        0x01, 0x02 -> {
                            if (fin) {
                                handleWsMessage(opcode, payload)
                            } else {
                                fragOpcode = opcode
                                fragBuf.reset()
                                fragBuf.write(payload)
                            }
                        }
                        0x00 -> {
                            fragBuf.write(payload)
                            if (fin && fragOpcode != -1) {
                                handleWsMessage(fragOpcode, fragBuf.toByteArray())
                                fragOpcode = -1
                                fragBuf.reset()
                            }
                        }
                    }
                }
            } catch (e: Exception) {
                if (clientSocket === sock) {
                    onLog?.invoke("[Wi-Fi] 连接结束：${e.message}", R1LogEntry.Level.WARNING)
                }
            } finally {
                if (clientSocket === sock) {
                    clientSocket = null
                    clientOut = null
                    dlSession?.flushMeta()
                    if (dlErrorMsg == null && !downloadCancelled) {
                        dlErrorMsg = "Wi-Fi 连接已断开"
                    }
                    dlFinishDeferred?.complete(Unit)
                    _state.update {
                        it.copy(
                            isClientConnected = false,
                            isAuthenticated = false,
                            peerDescription = "",
                        )
                    }
                }
                runCatching { sock.close() }
            }
        }
    }

    private fun performWebSocketHandshake(input: InputStream, output: OutputStream): Boolean {
        val headerBytes = ByteArrayOutputStream()
        var state = 0
        while (headerBytes.size() < 8192) {
            val b = input.read()
            if (b < 0) return false
            headerBytes.write(b)
            state = when (state) {
                0 -> if (b == '\r'.code) 1 else 0
                1 -> if (b == '\n'.code) 2 else 0
                2 -> if (b == '\r'.code) 3 else 0
                3 -> if (b == '\n'.code) 4 else 0
                else -> 0
            }
            if (state == 4) break
        }
        val reqText = headerBytes.toString("UTF-8")
        val keyLine = reqText.lines().firstOrNull { it.startsWith("Sec-WebSocket-Key:", ignoreCase = true) }
            ?: return false
        val wsKey = keyLine.substringAfter(":").trim()
        val acceptRaw = MessageDigest.getInstance("SHA-1")
            .digest((wsKey + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").toByteArray(Charsets.UTF_8))
        val accept = Base64.getEncoder().encodeToString(acceptRaw)
        val resp = "HTTP/1.1 101 Switching Protocols\r\n" +
            "Upgrade: websocket\r\n" +
            "Connection: Upgrade\r\n" +
            "Sec-WebSocket-Accept: $accept\r\n\r\n"
        output.write(resp.toByteArray(Charsets.UTF_8))
        output.flush()
        return true
    }

    private fun readExact(input: InputStream, count: Int): ByteArray? {
        val buf = ByteArray(count)
        var off = 0
        while (off < count) {
            val r = input.read(buf, off, count - off)
            if (r < 0) return null
            off += r
        }
        return buf
    }

    private fun sendRawWsFrame(opcode: Int, payload: ByteArray) {
        val out = clientOut ?: return
        synchronized(writeLock) {
            try {
                val hdr = ByteArrayOutputStream()
                hdr.write(0x80 or (opcode and 0x0F))
                val len = payload.size
                when {
                    len <= 125 -> hdr.write(len)
                    len <= 65535 -> {
                        hdr.write(126)
                        hdr.write((len ushr 8) and 0xFF)
                        hdr.write(len and 0xFF)
                    }
                    else -> {
                        hdr.write(127)
                        val l64 = len.toLong()
                        for (shift in 56 downTo 0 step 8) {
                            hdr.write(((l64 ushr shift) and 0xFF).toInt())
                        }
                    }
                }
                out.write(hdr.toByteArray())
                out.write(payload)
                out.flush()
            } catch (_: Exception) {
            }
        }
    }

    private fun sendBinaryFrame(cmder: Int, json: JSONObject? = null) {
        val frame = R1WifiFrame.encode(cmder, json)
        if (cmder != 3) {
            onLog?.invoke("[Wi-Fi] -> tx cmder=$cmder len=${frame.size} json=${json?.toString() ?: "nil"}", R1LogEntry.Level.INFO)
        }
        sendRawWsFrame(0x02, frame)
    }

    private fun sendTextFrame(text: String) {
        sendRawWsFrame(0x01, text.toByteArray(Charsets.UTF_8))
    }

    private fun jsonIntIgnoreCase(json: JSONObject?, key: String): Int? {
        if (json == null) return null
        val keys = json.keys()
        while (keys.hasNext()) {
            val k = keys.next()
            if (k.equals(key, ignoreCase = true)) {
                return runCatching { json.getInt(k) }.getOrNull()
                    ?: runCatching { json.getString(k).toInt() }.getOrNull()
            }
        }
        return null
    }

    private fun handleWsMessage(opcode: Int, raw: ByteArray) {
        if (opcode == 0x01 || raw.contentEquals("client ping".toByteArray(Charsets.UTF_8))) {
            val text = String(raw, Charsets.UTF_8)
            if (text.contains("ping", ignoreCase = true)) {
                sendTextFrame("server pong")
                return
            }
            onLog?.invoke("[Wi-Fi] <- 收到文本帧：$text", R1LogEntry.Level.INFO)
            return
        }

        val decoded = R1WifiFrame.decode(raw) ?: return
        val js = decoded.json
        if (decoded.cmder != 13 && decoded.cmder != 3) {
            onLog?.invoke("[Wi-Fi] <- rx cmder=${decoded.cmder} json=${js?.toString() ?: "nil"} bin=${decoded.binData.size}B", R1LogEntry.Level.INFO)
        }

        when (decoded.cmder) {
            2 -> {
                // 实机固件在鉴权通过后回复 cmder=2 {"Status":1}
                val authStatus = jsonIntIgnoreCase(js, "status")
                if (authStatus != null) {
                    if (!_state.value.isAuthenticated) {
                        _state.update {
                            it.copy(
                                isAuthenticated = true,
                                statusBanner = "Wi-Fi 高速通道已就绪！可直接高速导出",
                            )
                        }
                        onLog?.invoke("[Wi-Fi] <- 鉴权成功 Status=$authStatus，拉取文件列表...", R1LogEntry.Level.SUCCESS)
                        scope.launch { refreshFileList() }
                    }
                    return
                }

                val now = System.currentTimeMillis()
                if (now - lastAuthSentMs < 1500L) {
                    authReplyCount++
                    if (authReplyCount <= 3) {
                        onLog?.invoke("[Wi-Fi] 忽略 1.5s 内重复 cmder=2", R1LogEntry.Level.WARNING)
                    }
                    return
                }
                lastAuthSentMs = now
                authReplyCount = 0
                val tok = R1Protocol.token16String(currentRawToken, currentDirectToken)
                val stamp = (now / 1000L).toInt()
                sendBinaryFrame(2, JSONObject().put("token", tok).put("stamp", stamp))
            }

            1 -> {
                _state.update { it.copy(isAuthenticated = true, statusBanner = "Wi-Fi 高速通道已就绪！") }
                onLog?.invoke("[Wi-Fi] <- 收到 cmder=1 握手成功", R1LogEntry.Level.SUCCESS)
                scope.launch { refreshFileList() }
            }

            3 -> sendBinaryFrame(3)

            4 -> {
                stopDeferred?.complete(Unit)
                stopDeferred = null
            }

            11 -> {
                val count = jsonIntIgnoreCase(js, "count") ?: 0
                val items = R1WifiFrame.parseSessionItems(decoded.binData)
                listDeferred?.complete(count to items)
            }

            12 -> {
                val status = jsonIntIgnoreCase(js, "status") ?: 0
                if (status != 0) {
                    dlErrorMsg = "设备返回错误 status=$status"
                    dlFinishDeferred?.complete(Unit)
                }
            }

            13 -> {
                val sess = dlSession ?: return
                val sid = jsonIntIgnoreCase(js, "session") ?: return
                val off = jsonIntIgnoreCase(js, "offset") ?: return
                if (sid != sess.sessionId || off < 0) return
                val declared = jsonIntIgnoreCase(js, "length") ?: decoded.binData.size
                val n = minOf(declared, decoded.binData.size)
                if (n > 0) {
                    val (unique, _, isComplete) = sess.writeChunk(off, decoded.binData, n)
                    val now = System.currentTimeMillis()
                    if (isComplete || now - sess.lastUiPushMs >= 150L) {
                        sess.lastUiPushMs = now
                        val dt = maxOf(0.05, (now - sess.startedMs) / 1000.0)
                        val delta = maxOf(0, unique - sess.initialResumedBytes)
                        _state.update {
                            it.copy(
                                downloadReceived = unique,
                                downloadSpeedKBps = delta / dt / 1024.0,
                            )
                        }
                    }
                    if (isComplete) {
                        dlFinishDeferred?.complete(Unit)
                    }
                }
            }

            14 -> {
                val status = jsonIntIgnoreCase(js, "status") ?: -1
                deleteDeferred?.complete(status == 0)
            }
        }
    }

    companion object {
        fun localIPv4List(): List<String> = runCatching {
            NetworkInterface.getNetworkInterfaces().toList()
                .filter { it.isUp && !it.isLoopback }
                .flatMap { it.inetAddresses.toList() }
                .filterIsInstance<Inet4Address>()
                .mapNotNull { it.hostAddress }
                .distinct()
        }.getOrDefault(emptyList())
    }
}
