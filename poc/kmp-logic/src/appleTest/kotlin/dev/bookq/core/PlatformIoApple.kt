package dev.bookq.core

import kotlinx.cinterop.ExperimentalForeignApi
import kotlinx.cinterop.addressOf
import kotlinx.cinterop.convert
import kotlinx.cinterop.toKString
import kotlinx.cinterop.usePinned
import platform.posix.SEEK_END
import platform.posix.SEEK_SET
import platform.posix.fclose
import platform.posix.fopen
import platform.posix.fread
import platform.posix.fseek
import platform.posix.ftell
import platform.posix.getenv

@OptIn(ExperimentalForeignApi::class)
actual fun readTextFile(path: String): String? {
    val fp = fopen(path, "rb") ?: return null
    try {
        fseek(fp, 0, SEEK_END)
        val len = ftell(fp).toInt()
        fseek(fp, 0, SEEK_SET)
        if (len <= 0) return ""
        val bytes = ByteArray(len)
        bytes.usePinned { pinned ->
            val got = fread(pinned.addressOf(0), 1u, len.convert(), fp)
            if (got.toInt() != len) return null
        }
        return bytes.decodeToString()
    } finally {
        fclose(fp)
    }
}

@OptIn(ExperimentalForeignApi::class)
actual fun getenvOrNull(name: String): String? = getenv(name)?.toKString()
