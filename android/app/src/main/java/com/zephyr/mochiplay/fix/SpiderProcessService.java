package com.zephyr.mochiplay.fix;

import android.app.Service;
import android.content.Intent;
import android.os.Binder;
import android.os.IBinder;
import android.os.Parcel;
import android.os.ParcelFileDescriptor;
import android.os.Process;
import android.util.Log;

import org.json.JSONObject;

import java.io.File;
import java.io.FileInputStream;
import java.io.OutputStream;
import java.util.LinkedHashMap;
import java.util.Map;
import java.util.concurrent.LinkedBlockingQueue;
import java.util.concurrent.RejectedExecutionException;
import java.util.concurrent.ThreadFactory;
import java.util.concurrent.ThreadPoolExecutor;
import java.util.concurrent.TimeUnit;

/**
 * v0.28.18 spider process isolation: this service is declared
 * with android:process=":spider" (binary AXML edit in the
 * incremental package; source manifest mirrors it), so every
 * spider jar execution — DexClassLoader, Guard Init, instance
 * creation, method invoke, local proxy server — happens in this
 * process, never in the Flutter main process. A Guard native
 * SIGSEGV now kills only :spider; the main process sees pipe EOF
 * and reports a readable error instead of the whole app dying.
 *
 * Protocol (client: SpiderNativeFix.remoteDispatch):
 *   transact 1: request JSON string (or overflow file path when
 *               >512KB) + ParcelFileDescriptor pipe write end.
 *               A worker thread first writes an "ACK <pid>\n"
 *               frame (execution started), then the result JSON
 *               {"ok":true,"result":{...}} /
 *               {"ok":false,"error":"..."} and closes the pipe.
 *               The pipe avoids the 1MB Binder transaction limit
 *               for large detail/search results (cap 8M chars).
 *   transact 2: ping; reply is pid + process name so the client
 *               can verify this really is the :spider process
 *               and kill it on a hard deadline.
 *
 * Request/result contents are never logged (ext may carry pan
 * credentials); only method/api/lengths.
 */
public final class SpiderProcessService extends Service {

    private static final String TAG = "SpiderJarFix";
    static final int TX_DISPATCH = 1;
    static final int TX_PING = 2;

    private volatile boolean inSpiderProcess = false;

    private final ThreadPoolExecutor workers = new ThreadPoolExecutor(
            2, 4, 60, TimeUnit.SECONDS, new LinkedBlockingQueue<Runnable>(64),
            new ThreadFactory() {
                @Override
                public Thread newThread(Runnable r) {
                    Thread t = new Thread(r, "spider-ipc");
                    t.setDaemon(true);
                    return t;
                }
            });

    private final IBinder binder = new Binder() {
        @Override
        protected boolean onTransact(int code, Parcel data, Parcel reply,
                                     int flags) {
            try {
                if (code == TX_PING) {
                    if (reply != null) {
                        reply.writeInt(Process.myPid());
                        reply.writeString(
                                SpiderNativeFix.currentProcessName());
                    }
                    return true;
                }
                if (code != TX_DISPATCH) {
                    return super.onTransact(code, data, reply, flags);
                }
                final String requestJson = data.readString();
                final String requestFile = data.readString();
                final ParcelFileDescriptor pfd =
                        data.readParcelable(
                                ParcelFileDescriptor.class.getClassLoader());
                if (pfd == null) return true;
                if (!inSpiderProcess) {
                    // Fail closed: if android:process was silently
                    // ignored, running jar code here would put it
                    // back in the main process. Report instead.
                    writeFrame(pfd, ackLine());
                    writeFrame(pfd, errorJson(
                            "spider 服务未运行在独立进程"
                                    + "（manifest process 未生效），"
                                    + "已拒绝在主进程执行 jar"));
                    closeQuietly(pfd);
                    return true;
                }
                try {
                    workers.execute(new Runnable() {
                        @Override
                        public void run() {
                            handle(requestJson, requestFile, pfd);
                        }
                    });
                } catch (RejectedExecutionException e) {
                    writeFrame(pfd, ackLine());
                    writeFrame(pfd,
                            errorJson("spider 正忙（并发已达上限），请稍后再试"));
                    closeQuietly(pfd);
                }
                return true;
            } catch (Throwable t) {
                Log.w(TAG, "spider-ipc transact failed: " + t);
                return true;
            }
        }
    };

    @Override
    public void onCreate() {
        super.onCreate();
        inSpiderProcess = SpiderNativeFix.initSpiderProcess(this);
        Log.i(TAG, "spider-process service onCreate pid=" + Process.myPid()
                + " process=" + SpiderNativeFix.currentProcessName()
                + " isolated=" + inSpiderProcess);
    }

    @Override
    public IBinder onBind(Intent intent) {
        return binder;
    }

    @Override
    public int onStartCommand(Intent intent, int flags, int startId) {
        return START_NOT_STICKY;
    }

    @Override
    public void onDestroy() {
        workers.shutdownNow();
        super.onDestroy();
    }

    private void handle(String requestJson, String requestFile,
                        ParcelFileDescriptor pfd) {
        OutputStream out = null;
        String method = "";
        try {
            out = new ParcelFileDescriptor.AutoCloseOutputStream(pfd);
            // ACK first: from here on the client must not retry
            // blindly, because execution may have side effects
            // (action submissions, a Guard call that crashes).
            out.write(ackLine().getBytes("UTF-8"));
            out.flush();

            String json = requestJson;
            if (json == null || json.isEmpty()) {
                json = readOverflowFile(requestFile);
            }
            JSONObject request = new JSONObject(json);
            method = request.optString("method", "");
            Object argsValue = SpiderNativeFix.fromJsonValue(
                    request.opt("args"));
            @SuppressWarnings("unchecked")
            Map<String, Object> args = argsValue instanceof Map
                    ? (Map<String, Object>) argsValue
                    : new LinkedHashMap<String, Object>();
            SpiderNativeFix.normalizeCallArgs(method, args);
            Log.i(TAG, "spider-ipc exec method=" + method
                    + " api=" + stringArg(args, "api")
                    + " spiderMethod=" + stringArg(args, "method")
                    + " reqLen=" + json.length());
            Map result = SpiderNativeFix.executeLocalDispatch(method, args);
            JSONObject envelope = new JSONObject();
            envelope.put("ok", true);
            envelope.put("result",
                    SpiderNativeFix.toJsonValue(result));
            byte[] bytes = envelope.toString().getBytes("UTF-8");
            out.write(bytes);
            out.flush();
            Log.i(TAG, "spider-ipc done method=" + method
                    + " respLen=" + bytes.length);
            if ("clearCache".equals(method)) {
                // Fully unload jar native libraries: exit after the
                // reply is flushed; next call cold-starts :spider.
                final OutputStream toClose = out;
                out = null;
                closeQuietly(toClose);
                Log.i(TAG, "spider-process exit after clearCache");
                Thread.sleep(300);
                Process.killProcess(Process.myPid());
            }
        } catch (Throwable t) {
            // Spider-side errors keep their readable (tagged)
            // message; the client rethrows it unchanged so Dart
            // classification sees the same text as before.
            String message = t.getMessage();
            if (message == null || message.isEmpty()) {
                message = t.getClass().getSimpleName();
            }
            Log.w(TAG, "spider-ipc error method=" + method
                    + " error=" + message);
            if (out != null) {
                try {
                    out.write(errorJson(message).getBytes("UTF-8"));
                    out.flush();
                } catch (Throwable ignored) {
                    // Client already gone (main process died).
                }
            }
        } finally {
            closeQuietly(out);
            if (requestFile != null && !requestFile.isEmpty()) {
                try {
                    new File(requestFile).delete();
                } catch (Throwable ignored) {
                }
            }
        }
    }

    private static String stringArg(Map<String, Object> args, String key) {
        Object value = args.get(key);
        return value == null ? "" : String.valueOf(value);
    }

    private static String ackLine() {
        return "ACK " + Process.myPid() + "\n";
    }

    private static String errorJson(String message) {
        try {
            JSONObject envelope = new JSONObject();
            envelope.put("ok", false);
            envelope.put("error", message);
            return envelope.toString();
        } catch (Throwable t) {
            return "{\"ok\":false,\"error\":\"spider error\"}";
        }
    }

    private static void writeFrame(ParcelFileDescriptor pfd, String text) {
        OutputStream out = null;
        try {
            out = new ParcelFileDescriptor.AutoCloseOutputStream(
                    pfd.dup());
            out.write(text.getBytes("UTF-8"));
            out.flush();
        } catch (Throwable ignored) {
        } finally {
            closeQuietly(out);
        }
    }

    private static String readOverflowFile(String path) throws Exception {
        File file = new File(path);
        byte[] bytes = new byte[(int) file.length()];
        FileInputStream in = new FileInputStream(file);
        try {
            int off = 0;
            while (off < bytes.length) {
                int read = in.read(bytes, off, bytes.length - off);
                if (read < 0) break;
                off += read;
            }
            return new String(bytes, 0, off, "UTF-8");
        } finally {
            in.close();
        }
    }

    private static void closeQuietly(OutputStream out) {
        if (out != null) {
            try {
                out.close();
            } catch (Throwable ignored) {
            }
        }
    }

    private static void closeQuietly(ParcelFileDescriptor pfd) {
        if (pfd != null) {
            try {
                pfd.close();
            } catch (Throwable ignored) {
            }
        }
    }
}
