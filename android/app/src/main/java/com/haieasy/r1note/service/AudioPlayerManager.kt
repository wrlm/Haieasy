package com.haieasy.r1note.service

import android.content.Context
import android.content.Intent
import android.media.MediaMetadataRetriever
import android.media.MediaPlayer
import android.media.PlaybackParams
import androidx.core.content.FileProvider
import com.haieasy.r1note.protocol.R1Protocol
import com.haieasy.r1note.protocol.R1RemoteFile
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import java.io.File

data class LocalRecordingItem(
    val file: File,
    val name: String,
    val sizeBytes: Long,
    val modifiedMs: Long,
    val durationSeconds: Double,
) {
    val id: String get() = file.absolutePath
}

data class AudioUiState(
    val recordings: List<LocalRecordingItem> = emptyList(),
    val currentPath: String? = null,
    val isPlaying: Boolean = false,
    val currentTimeSeconds: Double = 0.0,
    val durationSeconds: Double = 0.0,
    val playbackRate: Float = 1.0f,
    val playerError: String? = null,
)

class AudioPlayerManager(private val context: Context) {
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)

    private val _state = MutableStateFlow(AudioUiState())
    val state: StateFlow<AudioUiState> = _state.asStateFlow()

    private var mediaPlayer: MediaPlayer? = null
    private var progressJob: Job? = null

    val recordingsDir: File
        get() {
            val base = context.getExternalFilesDir("Recordings") ?: File(context.filesDir, "Recordings")
            if (!base.exists()) base.mkdirs()
            return base
        }

    init {
        reloadRecordings()
    }

    fun saveRecordingData(data: ByteArray, suggestedBaseName: String): File {
        val ext = if (R1Protocol.isLikelyMP3(data)) "mp3" else "avo"
        val target = File(recordingsDir, "$suggestedBaseName.$ext")
        target.writeBytes(data)
        reloadRecordings()
        return target
    }

    /** 零内存拷贝保存大文件录音（仅读取首 4 字节判断 MP3 头后移动/复制文件） */
    fun saveRecordingFile(tempFile: File, suggestedBaseName: String): File {
        val head = ByteArray(4)
        val readLen = runCatching {
            tempFile.inputStream().use { it.read(head) }
        }.getOrDefault(0)
        val ext = if (readLen >= 2 && R1Protocol.isLikelyMP3(head)) "mp3" else "avo"
        var target = File(recordingsDir, "$suggestedBaseName.$ext")
        var suffix = 2
        while (target.exists()) {
            target = File(recordingsDir, "${suggestedBaseName}_$suffix.$ext")
            suffix++
        }
        if (!tempFile.renameTo(target)) {
            tempFile.copyTo(target, overwrite = true)
            tempFile.delete()
        }
        reloadRecordings()
        return target
    }

    fun reloadRecordings() {
        val dir = recordingsDir
        val files = dir.listFiles()
            ?.filter { it.isFile && it.extension.lowercase() in setOf("mp3", "avo", "wav", "m4a") }
            ?.sortedByDescending { it.lastModified() }
            ?: emptyList()

        val items = files.map { f ->
            LocalRecordingItem(
                file = f,
                name = f.name,
                sizeBytes = f.length(),
                modifiedMs = f.lastModified(),
                durationSeconds = readDurationSeconds(f),
            )
        }
        _state.update { it.copy(recordings = items) }
    }

    private fun readDurationSeconds(file: File): Double = runCatching {
        val mmr = MediaMetadataRetriever()
        try {
            mmr.setDataSource(file.absolutePath)
            val ms = mmr.extractMetadata(MediaMetadataRetriever.METADATA_KEY_DURATION)?.toLongOrNull() ?: 0L
            ms / 1000.0
        } finally {
            mmr.release()
        }
    }.getOrDefault(0.0)

    fun localRecordingFor(remote: R1RemoteFile): LocalRecordingItem? {
        val suffix = "_${remote.sessionId}."
        return _state.value.recordings.firstOrNull { it.name.contains(suffix) }
    }

    fun isCurrentFile(file: File): Boolean = _state.value.currentPath == file.absolutePath

    fun togglePlay(file: File) {
        if (isCurrentFile(file) && mediaPlayer != null) {
            toggleCurrentPlayback()
        } else {
            startPlayback(file)
        }
    }

    fun toggleCurrentPlayback() {
        val mp = mediaPlayer ?: return
        if (mp.isPlaying) {
            mp.pause()
            stopTimer()
            _state.update { it.copy(isPlaying = false, currentTimeSeconds = mp.currentPosition / 1000.0) }
        } else {
            runCatching {
                mp.playbackParams = PlaybackParams().setSpeed(_state.value.playbackRate)
            }
            mp.start()
            startTimer()
            _state.update { it.copy(isPlaying = true) }
        }
    }

    fun startPlayback(file: File) {
        stopPlayback()
        _state.update { it.copy(playerError = null) }
        try {
            val mp = MediaPlayer().apply {
                setDataSource(file.absolutePath)
                prepare()
                runCatching {
                    playbackParams = PlaybackParams().setSpeed(_state.value.playbackRate)
                }
                setOnCompletionListener {
                    stopTimer()
                    _state.update { s -> s.copy(isPlaying = false, currentTimeSeconds = 0.0) }
                }
                start()
            }
            mediaPlayer = mp
            _state.update {
                it.copy(
                    currentPath = file.absolutePath,
                    isPlaying = true,
                    currentTimeSeconds = 0.0,
                    durationSeconds = mp.duration / 1000.0,
                )
            }
            startTimer()
        } catch (e: Exception) {
            _state.update { it.copy(playerError = "播放失败：${e.message}") }
        }
    }

    fun seekTo(seconds: Double) {
        val mp = mediaPlayer ?: return
        val ms = (seconds * 1000.0).toInt().coerceIn(0, mp.duration)
        mp.seekTo(ms)
        _state.update { it.copy(currentTimeSeconds = ms / 1000.0) }
    }

    fun cyclePlaybackRate() {
        val rates = listOf(1.0f, 1.25f, 1.5f, 2.0f)
        val cur = _state.value.playbackRate
        val next = rates[(rates.indexOf(cur) + 1) % rates.size]
        _state.update { it.copy(playbackRate = next) }
        mediaPlayer?.let { mp ->
            val wasPlaying = mp.isPlaying
            runCatching {
                mp.playbackParams = PlaybackParams().setSpeed(next)
                if (!wasPlaying) mp.pause()
            }
        }
    }

    fun stopPlayback() {
        stopTimer()
        runCatching {
            mediaPlayer?.stop()
            mediaPlayer?.release()
        }
        mediaPlayer = null
        _state.update {
            it.copy(
                currentPath = null,
                isPlaying = false,
                currentTimeSeconds = 0.0,
                durationSeconds = 0.0,
            )
        }
    }

    fun renameRecording(item: LocalRecordingItem, newNameWithoutExt: String): Boolean {
        val cleaned = newNameWithoutExt.trim().replace("/", "-")
        if (cleaned.isEmpty()) return false
        val ext = item.file.extension
        val target = File(item.file.parentFile, "$cleaned.$ext")
        if (target.absolutePath == item.file.absolutePath) return true
        if (target.exists()) return false

        val wasPlaying = isCurrentFile(item.file)
        if (wasPlaying) stopPlayback()

        val ok = item.file.renameTo(target)
        if (ok) {
            val oldTxt = SpeechTranscriptionManager.transcriptFile(item.file)
            val newTxt = SpeechTranscriptionManager.transcriptFile(target)
            if (oldTxt.exists()) oldTxt.renameTo(newTxt)
            reloadRecordings()
        }
        return ok
    }

    fun deleteRecording(item: LocalRecordingItem) = deleteRecordings(listOf(item))

    fun deleteRecordings(items: List<LocalRecordingItem>) {
        if (items.isEmpty()) return
        for (item in items) {
            if (isCurrentFile(item.file)) stopPlayback()
            item.file.delete()
            SpeechTranscriptionManager.transcriptFile(item.file).delete()
        }
        reloadRecordings()
    }

    fun shareRecording(file: File) {
        val uri = FileProvider.getUriForFile(context, "${context.packageName}.fileprovider", file)
        val intent = Intent(Intent.ACTION_SEND).apply {
            type = if (file.extension.equals("mp3", true)) "audio/mpeg" else "application/octet-stream"
            putExtra(Intent.EXTRA_STREAM, uri)
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        }
        context.startActivity(Intent.createChooser(intent, "分享录音").addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
    }

    fun shareText(text: String) {
        val intent = Intent(Intent.ACTION_SEND).apply {
            type = "text/plain"
            putExtra(Intent.EXTRA_TEXT, text)
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        }
        context.startActivity(Intent.createChooser(intent, "分享转写文稿").addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
    }

    private fun startTimer() {
        stopTimer()
        progressJob = scope.launch {
            while (isActive) {
                val mp = mediaPlayer
                if (mp != null && mp.isPlaying) {
                    _state.update { it.copy(currentTimeSeconds = mp.currentPosition / 1000.0) }
                }
                delay(200)
            }
        }
    }

    private fun stopTimer() {
        progressJob?.cancel()
        progressJob = null
    }
}
