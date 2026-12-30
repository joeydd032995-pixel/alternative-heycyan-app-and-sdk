package com.fersaiyan.cyanbridge.shared.platform

import platform.Foundation.NSData

/**
 * Glasses capabilities for the Swift Muse Gadget stack (host app).
 * Implemented by IosAppController; Swift calls through the registry.
 */
interface IosMuseGadgetGlasses {
    /** Capture a fast glasses still (watch/live); callback receives JPEG bytes or null. */
    fun capturePhoto(done: (NSData?) -> Unit)

    /** Capture the sharpest still available (reading/screens); may take tens of seconds over BLE. */
    fun capturePhotoSharp(done: (NSData?) -> Unit)

    /** Speak text through the existing TTS path. */
    fun speak(text: String)

    /** Short status line: connection + battery. */
    fun status(): String
}

object IosMuseGadgetRegistry {
    var glasses: IosMuseGadgetGlasses? = null
}
