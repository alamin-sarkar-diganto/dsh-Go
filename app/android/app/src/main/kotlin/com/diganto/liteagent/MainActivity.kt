package com.diganto.liteagent

import android.app.Activity
import android.content.Intent
import android.net.Uri
import android.provider.DocumentsContract
import android.provider.DocumentsContract.Document.COLUMN_DISPLAY_NAME
import android.provider.DocumentsContract.Document.COLUMN_DOCUMENT_ID
import android.provider.DocumentsContract.Document.COLUMN_MIME_TYPE
import android.provider.DocumentsContract.Document.COLUMN_SIZE
import androidx.core.content.FileProvider
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.ByteArrayOutputStream
import java.io.File

class MainActivity : FlutterActivity() {

    /// Result waiting on the ACTION_OPEN_DOCUMENT_TREE picker.
    private var pendingPick: MethodChannel.Result? = null

    /// lite_agent/native channel (v1.2 phone control + native helpers).
    private lateinit var nativeLite: NativeLiteHandler

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        val messenger = flutterEngine.dartExecutor.binaryMessenger
        nativeLite = NativeLiteHandler(this)
        nativeLite.register(messenger)
        LinuxEnvHandler(this).register(messenger)
        LlamaHandler(this).register(messenger)

        MethodChannel(messenger, "lite_agent/install")
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "installApk" -> {
                        val path = call.argument<String>("path")
                        if (path.isNullOrEmpty()) {
                            result.error("no_path", "APK path missing", null)
                        } else {
                            try {
                                val file = File(path)
                                val uri = FileProvider.getUriForFile(
                                    this, "$packageName.fileprovider", file
                                )
                                val intent = Intent(Intent.ACTION_VIEW).apply {
                                    setDataAndType(uri, "application/vnd.android.package-archive")
                                    addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                                    addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                                }
                                startActivity(intent)
                                result.success(true)
                            } catch (e: Exception) {
                                result.error("install_failed", e.message, null)
                            }
                        }
                    }
                    else -> result.notImplemented()
                }
            }

        // Playground: SAF tree access to one user-picked folder.
        // No broad storage permission; the grant covers that tree only.
        MethodChannel(messenger, "lite_agent/playground")
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "pickFolder" -> pickFolder(result)
                    "list", "read", "write", "readBytes", "writeBytes" -> {
                        val treeUri = call.argument<String>("treeUri")
                        if (treeUri.isNullOrEmpty()) {
                            result.error("bad_args", "Playground folder URI missing", null)
                            return@setMethodCallHandler
                        }
                        val uri = Uri.parse(treeUri)
                        val path = call.argument<String>("path") ?: ""
                        val content = call.argument<String>("content") ?: ""
                        val bytes = call.argument<ByteArray>("bytes")
                        // ContentResolver walks can be slow; keep them off
                        // the platform thread, answer back on it.
                        runIo(result) {
                            when (call.method) {
                                "list" -> listTree(uri)
                                "read" -> readPlaygroundFile(uri, path)
                                "readBytes" -> readPlaygroundBytes(uri, path)
                                "writeBytes" -> writePlaygroundBytes(
                                    uri, path,
                                    bytes ?: throw IllegalStateException("Bytes missing")
                                )
                                else -> writePlaygroundFile(uri, path, content)
                            }
                        }
                    }
                    else -> result.notImplemented()
                }
            }
    }

    private fun runIo(result: MethodChannel.Result, block: () -> Any?) {
        Thread {
            try {
                val value = block()
                runOnUiThread { result.success(value) }
            } catch (e: Exception) {
                runOnUiThread {
                    result.error(
                        "playground_error",
                        e.message ?: "Playground operation failed",
                        null
                    )
                }
            }
        }.start()
    }

    // ------------------------------------------------------------ picking

    private fun pickFolder(result: MethodChannel.Result) {
        if (pendingPick != null) {
            result.error("busy", "Folder picker already open", null)
            return
        }
        pendingPick = result
        val intent = Intent(Intent.ACTION_OPEN_DOCUMENT_TREE).apply {
            addFlags(
                Intent.FLAG_GRANT_READ_URI_PERMISSION or
                    Intent.FLAG_GRANT_WRITE_URI_PERMISSION or
                    Intent.FLAG_GRANT_PERSISTABLE_URI_PERMISSION
            )
        }
        try {
            @Suppress("DEPRECATION")
            startActivityForResult(intent, REQUEST_PICK_FOLDER)
        } catch (e: Exception) {
            pendingPick = null
            result.error("picker_failed", e.message, null)
        }
    }

    @Deprecated("Deprecated in Java")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (::nativeLite.isInitialized &&
            nativeLite.onActivityResult(requestCode, resultCode, data)
        ) {
            return
        }
        if (requestCode != REQUEST_PICK_FOLDER) return
        val pending = pendingPick ?: return
        pendingPick = null
        val uri = data?.data
        if (resultCode != Activity.RESULT_OK || uri == null) {
            pending.success(null) // user cancelled
            return
        }
        try {
            val flags = (data.flags) and
                (Intent.FLAG_GRANT_READ_URI_PERMISSION or
                    Intent.FLAG_GRANT_WRITE_URI_PERMISSION)
            contentResolver.takePersistableUriPermission(uri, flags)
        } catch (e: SecurityException) {
            // Grant may not be persistable on some providers; list/read
            // will surface the real error if access is missing.
        }
        pending.success(mapOf("uri" to uri.toString(), "name" to treeDisplayName(uri)))
    }

    private fun treeDisplayName(treeUri: Uri): String {
        val docId = DocumentsContract.getTreeDocumentId(treeUri)
        val docUri = DocumentsContract.buildDocumentUriUsingTree(treeUri, docId)
        try {
            contentResolver.query(
                docUri, arrayOf(COLUMN_DISPLAY_NAME), null, null, null
            )?.use { cursor ->
                if (cursor.moveToFirst()) {
                    val name = cursor.getString(0)
                    if (!name.isNullOrEmpty()) return name
                }
            }
        } catch (e: Exception) {
            // Fall through to the document id below.
        }
        return docId.substringAfterLast(':').substringAfterLast('/')
            .ifEmpty { docId }
    }

    // --------------------------------------------------------- tree walking

    private data class Child(
        val id: String,
        val name: String,
        val mime: String,
        val size: Long
    ) {
        val isDirectory: Boolean
            get() = mime == DocumentsContract.Document.MIME_TYPE_DIR
    }

    private fun queryChildren(treeUri: Uri, parentId: String): List<Child> {
        val uri = DocumentsContract.buildChildDocumentsUriUsingTree(treeUri, parentId)
        val projection = arrayOf(
            COLUMN_DOCUMENT_ID, COLUMN_DISPLAY_NAME, COLUMN_MIME_TYPE, COLUMN_SIZE
        )
        val children = mutableListOf<Child>()
        contentResolver.query(uri, projection, null, null, null)?.use { cursor ->
            val idIdx = cursor.getColumnIndexOrThrow(COLUMN_DOCUMENT_ID)
            val nameIdx = cursor.getColumnIndexOrThrow(COLUMN_DISPLAY_NAME)
            val mimeIdx = cursor.getColumnIndexOrThrow(COLUMN_MIME_TYPE)
            val sizeIdx = cursor.getColumnIndexOrThrow(COLUMN_SIZE)
            while (cursor.moveToNext()) {
                val id = cursor.getString(idIdx) ?: continue
                val name = cursor.getString(nameIdx) ?: continue
                children.add(
                    Child(
                        id = id,
                        name = name,
                        mime = cursor.getString(mimeIdx) ?: "",
                        size = if (cursor.isNull(sizeIdx)) 0L else cursor.getLong(sizeIdx)
                    )
                )
            }
        }
        return children
    }

    private fun findChild(treeUri: Uri, parentId: String, name: String): Child? =
        queryChildren(treeUri, parentId).firstOrNull { it.name == name }

    private fun listTree(treeUri: Uri): List<Map<String, Any>> {
        val entries = mutableListOf<Map<String, Any>>()
        val rootId = DocumentsContract.getTreeDocumentId(treeUri)
        // Stack of (documentId, relative prefix) still to walk.
        val stack = ArrayDeque<Pair<String, String>>()
        stack.addLast(rootId to "")
        while (stack.isNotEmpty() && entries.size < MAX_ENTRIES) {
            val (parentId, prefix) = stack.removeLast()
            for (child in queryChildren(treeUri, parentId)) {
                if (entries.size >= MAX_ENTRIES) break
                if (child.isDirectory && child.name in SKIP_DIRS) continue
                val path = if (prefix.isEmpty()) child.name else "$prefix/${child.name}"
                entries.add(
                    mapOf(
                        "path" to path,
                        "size" to if (child.isDirectory) 0L else child.size,
                        "isDirectory" to child.isDirectory
                    )
                )
                if (child.isDirectory) stack.addLast(child.id to path)
            }
        }
        entries.sortBy { it["path"] as String }
        return entries
    }

    private fun pathSegments(path: String): List<String> {
        val segments = path.split('/').filter { it.isNotEmpty() && it != "." }
        require(segments.isNotEmpty() && segments.none { it == ".." }) {
            "Invalid Playground path: $path"
        }
        return segments
    }

    private fun resolve(treeUri: Uri, segments: List<String>): Child? {
        var parentId = DocumentsContract.getTreeDocumentId(treeUri)
        var found: Child? = null
        for (segment in segments) {
            found = findChild(treeUri, parentId, segment) ?: return null
            parentId = found.id
        }
        return found
    }

    // ------------------------------------------------------------ read/write

    private fun readPlaygroundFile(treeUri: Uri, path: String): String {
        val file = resolve(treeUri, pathSegments(path))
            ?: throw IllegalStateException("File not found in Playground: $path")
        if (file.isDirectory) {
            throw IllegalStateException("Path is a folder, not a file: $path")
        }
        if (file.size > MAX_READ_BYTES) {
            throw IllegalStateException(
                "File is too large to read (${file.size} bytes, " +
                    "limit $MAX_READ_BYTES): $path"
            )
        }
        val docUri = DocumentsContract.buildDocumentUriUsingTree(treeUri, file.id)
        val input = contentResolver.openInputStream(docUri)
            ?: throw IllegalStateException("Could not open file: $path")
        input.use { stream ->
            val out = ByteArrayOutputStream()
            val buffer = ByteArray(64 * 1024)
            while (true) {
                val read = stream.read(buffer)
                if (read < 0) break
                out.write(buffer, 0, read)
                if (out.size() > MAX_READ_BYTES) {
                    throw IllegalStateException(
                        "File is too large to read (limit $MAX_READ_BYTES bytes): $path"
                    )
                }
            }
            return out.toString(Charsets.UTF_8.name())
        }
    }

    private fun writePlaygroundFile(treeUri: Uri, path: String, content: String): Boolean =
        writePlaygroundBytes(treeUri, path, content.toByteArray(Charsets.UTF_8))

    private fun readPlaygroundBytes(treeUri: Uri, path: String): ByteArray {
        val file = resolve(treeUri, pathSegments(path))
            ?: throw IllegalStateException("File not found in Playground: $path")
        if (file.isDirectory) {
            throw IllegalStateException("Path is a folder, not a file: $path")
        }
        if (file.size > MAX_BYTES) {
            throw IllegalStateException(
                "File is too large (${file.size} bytes, limit $MAX_BYTES): $path"
            )
        }
        val docUri = DocumentsContract.buildDocumentUriUsingTree(treeUri, file.id)
        val input = contentResolver.openInputStream(docUri)
            ?: throw IllegalStateException("Could not open file: $path")
        input.use { stream ->
            val out = ByteArrayOutputStream()
            val buffer = ByteArray(64 * 1024)
            while (true) {
                val read = stream.read(buffer)
                if (read < 0) break
                out.write(buffer, 0, read)
                if (out.size() > MAX_BYTES) {
                    throw IllegalStateException(
                        "File is too large (limit $MAX_BYTES bytes): $path"
                    )
                }
            }
            return out.toByteArray()
        }
    }

    private fun writePlaygroundBytes(treeUri: Uri, path: String, bytes: ByteArray): Boolean {
        val segments = pathSegments(path)
        var parentId = DocumentsContract.getTreeDocumentId(treeUri)
        for (dirName in segments.dropLast(1)) {
            val existing = findChild(treeUri, parentId, dirName)
            parentId = when {
                existing == null -> {
                    val parentUri =
                        DocumentsContract.buildDocumentUriUsingTree(treeUri, parentId)
                    val created = DocumentsContract.createDocument(
                        contentResolver,
                        parentUri,
                        DocumentsContract.Document.MIME_TYPE_DIR,
                        dirName
                    ) ?: throw IllegalStateException("Could not create folder: $dirName")
                    DocumentsContract.getDocumentId(created)
                }
                existing.isDirectory -> existing.id
                else -> throw IllegalStateException(
                    "Path segment is a file, not a folder: $dirName"
                )
            }
        }
        val fileName = segments.last()
        val existing = findChild(treeUri, parentId, fileName)
        if (existing != null && existing.isDirectory) {
            throw IllegalStateException("Path is a folder, not a file: $path")
        }
        val docUri = if (existing != null) {
            DocumentsContract.buildDocumentUriUsingTree(treeUri, existing.id)
        } else {
            val parentUri = DocumentsContract.buildDocumentUriUsingTree(treeUri, parentId)
            // octet-stream, not text/plain: some providers append ".txt"
            // when the MIME type's extension differs from the file name.
            DocumentsContract.createDocument(
                contentResolver, parentUri, "application/octet-stream", fileName
            ) ?: throw IllegalStateException("Could not create file: $path")
        }
        val output = contentResolver.openOutputStream(docUri, "wt")
            ?: throw IllegalStateException("Could not open file for writing: $path")
        output.use { it.write(bytes) }
        return true
    }

    companion object {
        private const val REQUEST_PICK_FOLDER = 4711
        private const val MAX_ENTRIES = 500
        private const val MAX_READ_BYTES = 2 * 1024 * 1024
        private const val MAX_BYTES = 256 * 1024 * 1024
        private val SKIP_DIRS = setOf(".git", "build", "node_modules")
    }
}
