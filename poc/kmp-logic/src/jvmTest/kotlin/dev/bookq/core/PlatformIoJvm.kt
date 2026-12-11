package dev.bookq.core

import java.io.File

actual fun readTextFile(path: String): String? =
    File(path).takeIf { it.isFile }?.readText()

actual fun getenvOrNull(name: String): String? = System.getenv(name)
