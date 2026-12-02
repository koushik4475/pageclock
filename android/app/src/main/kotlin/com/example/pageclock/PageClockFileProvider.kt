package com.example.pageclock

import androidx.core.content.FileProvider

/**
 * Dedicated provider class for secure, temporary access to verified update APKs.
 *
 * AndroidX recommends a concrete FileProvider subclass for device compatibility.
 */
class PageClockFileProvider : FileProvider()
