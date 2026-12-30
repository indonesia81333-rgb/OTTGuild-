# OneSignal keeps its own consumer rules; these cover the rest of the app.

# WebView JavaScript interfaces (none registered today, but safe if added later)
-keepclassmembers class * {
    @android.webkit.JavascriptInterface <methods>;
}

# Media3 ExoPlayer: keep names used via reflection for extractors/renderers
-keep class androidx.media3.** { *; }
-dontwarn androidx.media3.**

# Kotlin coroutines on Android
-dontwarn kotlinx.coroutines.**

# Harden release bytecode: flatten obfuscated classes, overload names, and hide source/line metadata
-repackageclasses ''
-allowaccessmodification
-overloadaggressively
-renamesourcefileattribute ""

# Strip verbose, debug, and info log statements from release builds
-assumenosideeffects class android.util.Log {
    public static int v(...);
    public static int d(...);
    public static int i(...);
}
