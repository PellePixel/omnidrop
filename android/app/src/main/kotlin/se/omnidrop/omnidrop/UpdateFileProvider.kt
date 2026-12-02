package se.omnidrop.omnidrop

import androidx.core.content.FileProvider

/** Own subclass so it never clashes with providers declared by plugins. */
class UpdateFileProvider : FileProvider()
