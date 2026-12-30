package online.ottguild.app

import android.app.Activity
import android.app.AlertDialog
import android.content.ActivityNotFoundException
import android.content.Intent
import android.content.pm.PackageManager
import android.content.pm.SigningInfo
import android.net.Uri
import android.os.Build
import android.provider.Settings
import android.widget.Toast
import androidx.core.content.FileProvider
import java.io.File
import java.io.IOException
import java.net.HttpURLConnection
import java.net.URL
import java.security.MessageDigest
import kotlin.concurrent.thread
import org.json.JSONObject

/** Checks GitHub releases, verifies signing certificate match, and offers to install updates. */
class Updater(private val activity: Activity) {
    private val repo = "indonesia81333-rgb/OTTGuild-"
    private val tagPattern = Regex("^build-\\d+$")
    private val maxRedirects = 5
    private val maxApkBytes = 100L * 1024L * 1024L
    private var waitingForPermission: File? = null

    fun check() {
        val info = activity.packageManager.getApplicationInfo(
            activity.packageName, PackageManager.GET_META_DATA)
        if (info.metaData?.getBoolean("selfUpdate") != true) return

        thread {
            try {
                val connection = openHttps("https://api.github.com/repos/$repo/releases/latest")
                val body = try {
                    connection.inputStream.bufferedReader().use { it.readText() }
                } finally {
                    connection.disconnect()
                }
                val tag = JSONObject(body).getString("tag_name")
                if (!tagPattern.matches(tag)) return@thread
                val latest = tag.removePrefix("build-").toLong()
                if (latest > installedVersion()) activity.runOnUiThread { offer(tag) }
            } catch (_: Exception) {
                // Offline or GitHub unavailable: try again at the next launch
            }
        }
    }

    /** Continues the install after the user allows it in Settings. */
    fun resume() {
        val file = waitingForPermission ?: return
        if (canInstall()) {
            waitingForPermission = null
            if (verifySignatureMatchesInstalled(file)) install(file)
            else {
                file.delete()
                toast("Update verification failed")
            }
        }
    }

    @Suppress("DEPRECATION")
    private fun installedVersion(): Long {
        val info = activity.packageManager.getPackageInfo(activity.packageName, 0)
        return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) info.longVersionCode
        else info.versionCode.toLong()
    }

    private fun openHttps(startUrl: String): HttpURLConnection {
        var current = URL(startUrl)
        repeat(maxRedirects + 1) {
            if (!current.protocol.equals("https", ignoreCase = true)) {
                throw IOException("Blocked non-HTTPS update URL")
            }
            val connection = (current.openConnection() as HttpURLConnection).apply {
                instanceFollowRedirects = false
                connectTimeout = 15000
                readTimeout = 30000
            }
            val code = connection.responseCode
            if (code in 300..399) {
                val location = connection.getHeaderField("Location")
                connection.disconnect()
                if (location.isNullOrBlank()) throw IOException("Empty redirect location")
                current = URL(current, location)
            } else if (code in 200..299) {
                return connection
            } else {
                connection.disconnect()
                throw IOException("Unexpected HTTP status: $code")
            }
        }
        throw IOException("Too many redirects")
    }

    private fun gone() = activity.isFinishing || activity.isDestroyed

    private fun offer(tag: String) {
        if (gone()) return
        AlertDialog.Builder(activity)
            .setTitle("New update available")
            .setMessage("A new version of OTTGuild is ready.")
            .setPositiveButton("Update now") { _, _ -> download(tag) }
            .setNegativeButton("Later", null)
            .show()
    }

    private fun download(tag: String) {
        if (!tagPattern.matches(tag)) {
            toast("Invalid update tag")
            return
        }
        val progress = AlertDialog.Builder(activity)
            .setTitle("Downloading update")
            .setMessage("Please wait...")
            .setCancelable(false)
            .show()
        thread {
            var tempFile: File? = null
            try {
                val folder = File(activity.cacheDir, "updates").apply { mkdirs() }
                tempFile = File(folder, "OTTGuild.apk.part")
                val file = File(folder, "OTTGuild.apk")
                val connection = openHttps(
                    "https://github.com/$repo/releases/download/$tag/OTTGuild.apk")
                try {
                    connection.inputStream.use { input ->
                        tempFile.outputStream().use { output ->
                            val buffer = ByteArray(16 * 1024)
                            var total = 0L
                            while (true) {
                                val read = input.read(buffer)
                                if (read == -1) break
                                total += read
                                if (total > maxApkBytes) throw IOException("Update APK exceeds size limit")
                                output.write(buffer, 0, read)
                            }
                        }
                    }
                } finally {
                    connection.disconnect()
                }
                if (!verifySignatureMatchesInstalled(tempFile)) {
                    tempFile.delete()
                    throw SecurityException("APK signing certificate mismatch")
                }
                if (file.exists()) file.delete()
                if (!tempFile.renameTo(file)) throw IOException("Failed to stage update APK")
                activity.runOnUiThread {
                    if (gone()) return@runOnUiThread
                    progress.dismiss()
                    if (canInstall()) install(file) else askPermission(file)
                }
            } catch (_: Exception) {
                tempFile?.delete()
                activity.runOnUiThread {
                    if (gone()) return@runOnUiThread
                    progress.dismiss()
                    toast("Update download or verification failed")
                }
            }
        }
    }

    @Suppress("DEPRECATION")
    private fun verifySignatureMatchesInstalled(apkFile: File): Boolean {
        return try {
            val pm = activity.packageManager
            val installedCerts = pm.getPackageInfo(
                activity.packageName, PackageManager.GET_SIGNING_CERTIFICATES
            ).signingInfo?.let(::signerDigests).orEmpty()
            val downloadedPkg = pm.getPackageArchiveInfo(
                apkFile.absolutePath, PackageManager.GET_SIGNING_CERTIFICATES
            ) ?: return false
            if (downloadedPkg.packageName != activity.packageName) return false
            val downloadedCerts = downloadedPkg.signingInfo?.let(::signerDigests).orEmpty()
            installedCerts.isNotEmpty() && downloadedCerts.any { it in installedCerts }
        } catch (_: Exception) {
            false
        }
    }

    private fun signerDigests(signingInfo: SigningInfo): Set<String> {
        val signers = (if (signingInfo.hasMultipleSigners()) signingInfo.apkContentsSigners
        else signingInfo.signingCertificateHistory).orEmpty()
        val digest = MessageDigest.getInstance("SHA-256")
        return signers.map { sig ->
            digest.digest(sig.toByteArray()).joinToString("") { "%02x".format(it) }
        }.toSet()
    }

    private fun canInstall() = Build.VERSION.SDK_INT < Build.VERSION_CODES.O ||
        activity.packageManager.canRequestPackageInstalls()

    private fun askPermission(file: File) {
        waitingForPermission = file
        toast("Allow OTTGuild to install updates, then go back")
        try {
            activity.startActivity(Intent(
                Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES,
                Uri.parse("package:${activity.packageName}")))
        } catch (_: ActivityNotFoundException) {
            toast("Open Settings and allow installs from OTTGuild")
        }
    }

    private fun install(file: File) {
        val uri = FileProvider.getUriForFile(activity, "${activity.packageName}.files", file)
        val intent = Intent(Intent.ACTION_VIEW)
            .setDataAndType(uri, "application/vnd.android.package-archive")
            .addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
        try {
            activity.startActivity(intent)
        } catch (_: ActivityNotFoundException) {
            toast("This device cannot install the update")
        }
    }

    private fun toast(text: String) = Toast.makeText(activity, text, Toast.LENGTH_LONG).show()
}
