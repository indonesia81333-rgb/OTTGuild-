package online.ottguild.app

import android.app.Activity
import android.content.pm.ApplicationInfo
import android.os.Debug
import java.io.File

/**
 * Best-effort runtime anti-debug and anti-instrumentation checks.
 *
 * Client-side checks cannot make an Android app impossible to reverse engineer,
 * but they raise the effort required for dynamic debugging and hooking.
 */
internal object IntegrityGuard {
    private val suspiciousLibs = arrayOf(
        "frida-agent",
        "frida-gadget",
        "libxposed",
        "xposedbridge",
        "substrate"
    )

    fun enforce(activity: Activity): Boolean {
        if (isCompromised(activity)) {
            activity.finishAffinity()
            return false
        }
        return true
    }

    private fun isCompromised(activity: Activity): Boolean {
        val debuggable = (activity.applicationInfo.flags and ApplicationInfo.FLAG_DEBUGGABLE) != 0
        if (debuggable) return true
        if (Debug.isDebuggerConnected() || Debug.waitingForDebugger()) return true
        if (System.getProperty("vxp") != null) return true
        if (hasSuspiciousMapping()) return true
        return false
    }

    private fun hasSuspiciousMapping(): Boolean {
        return try {
            File("/proc/self/maps").useLines { lines ->
                lines.any { line ->
                    val lower = line.lowercase()
                    suspiciousLibs.any { lower.contains(it) }
                }
            }
        } catch (_: Exception) {
            // Fail open on restricted SELinux/ROM environments so legitimate users are unaffected
            false
        }
    }
}
