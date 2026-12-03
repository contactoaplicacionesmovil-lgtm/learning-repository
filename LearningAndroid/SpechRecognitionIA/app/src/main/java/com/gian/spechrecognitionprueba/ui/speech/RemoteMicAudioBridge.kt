package com.gian.spechrecognitionprueba.ui.speech

import android.os.ParcelFileDescriptor
import com.google.mlkit.genai.common.audio.AudioSource
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.io.Closeable
import java.io.IOException
import java.net.InetSocketAddress
import java.net.Socket

/**
 * Puente de audio temporal para pruebas en dispositivos remotos (Android Device Streaming).
 * Recibe audio PCM 16-bit, 16 kHz, mono desde la PC vía `adb reverse tcp:5000 tcp:5000`
 * y lo entrega a ML Kit como un [AudioSource] en modo streaming.
 */
class RemoteMicAudioBridge(
    private val host: String = DEFAULT_HOST,
    private val port: Int = DEFAULT_PORT,
) : Closeable {

    private var socket: Socket? = null
    private var readSide: ParcelFileDescriptor? = null
    private var writeSide: ParcelFileDescriptor? = null
    private var streamingJob: Job? = null

    @Throws(IOException::class)
    suspend fun connectAndStart(scope: CoroutineScope): AudioSource {
        close()
        socket = withContext(Dispatchers.IO) {
            Socket().apply {
                connect(InetSocketAddress(host, port), CONNECT_TIMEOUT_MS)
            }
        }

        val pipe = ParcelFileDescriptor.createPipe()
        readSide = pipe[0]
        writeSide = pipe[1]

        streamingJob = scope.launch(Dispatchers.IO) {
            try {
                ParcelFileDescriptor.AutoCloseOutputStream(pipe[1]).use { out ->
                    socket?.getInputStream()?.use { input ->
                        val buffer = ByteArray(BUFFER_SIZE_BYTES)
                        while (isActive) {
                            val bytesRead = input.read(buffer)
                            if (bytesRead == -1) break
                            out.write(buffer, 0, bytesRead)
                            out.flush()
                        }
                    }
                }
            } catch (_: IOException) {
                // El socket o el pipe se cerraron al detener la escucha
            }
        }

        // AudioSource.fromPfd(pfd) usa STREAMING, PCM 16-bit, 16 kHz, Mono por defecto
        return AudioSource.fromPfd(pipe[0])
    }

    /**
     * Detiene el flujo entrante y cierra el extremo de escritura para señalar EOF a ML Kit.
     */
    fun stopStreaming() {
        streamingJob?.cancel()
        runCatching { socket?.close() }
        runCatching { writeSide?.close() }
        socket = null
        writeSide = null
        streamingJob = null
    }

    override fun close() {
        stopStreaming()
        runCatching { readSide?.close() }
        readSide = null
    }

    companion object {
        const val DEFAULT_HOST = "127.0.0.1"
        const val DEFAULT_PORT = 5000
        private const val CONNECT_TIMEOUT_MS = 3_000
        private const val BUFFER_SIZE_BYTES = 1024
    }
}
