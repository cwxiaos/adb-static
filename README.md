# Android ADB Builder (arm64-v8a)

Cross-compiles a standalone Android `arm64-v8a` `adb` binary (packaged as `libadb.so`) from `nmeum/android-tools` with Termux's Android compatibility patches via GitHub Actions. All third-party dependencies are statically linked; the resulting binary depends only on Android system libraries (`libc`, `libm`, `libdl`, `libz`, etc.).

# Why

I just need to run some adb commands locally, and there are some standalone adb build but they are really old, and somehow I need to embed it into and apk(I know termux is great to use) then execute it inside the same process.

## Usage

1. Open the **Actions** tab in this repository.
2. Select **Build Android libadb.so (nmeum/android-tools)**.
3. Click **Run workflow** (optionally override the target Android API level, default `30`).
4. Download the `adb-android-arm64-api30` artifact when the run completes to get `libadb.so` and `build-info.txt`.

## Embedding in an APK

Place `libadb.so` in `app/src/main/jniLibs/arm64-v8a/libadb.so` and execute it directly from `context.applicationInfo.nativeLibraryDir + "/libadb.so"` at runtime.
