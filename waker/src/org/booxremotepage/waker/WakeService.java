package org.booxremotepage.waker;

import android.app.AlarmManager;
import android.app.Notification;
import android.app.NotificationChannel;
import android.app.NotificationManager;
import android.app.PendingIntent;
import android.app.Service;
import android.content.Context;
import android.content.Intent;
import android.os.Handler;
import android.os.IBinder;
import android.os.Looper;
import android.os.PowerManager;
import android.os.SystemClock;
import android.util.Log;

import org.json.JSONObject;

import java.text.DateFormat;
import java.util.Date;

/**
 * Keeps one WebSocket open to the relay. The device is free to sleep: the
 * Wi-Fi chip wakes it when the relay sends a message, and an alarm wakes it
 * every few minutes to check the connection is still alive.
 */
public class WakeService extends Service {
    static final String TAG = "RemotePageWaker";
    static final String ACTION_HEARTBEAT = "org.booxremotepage.waker.HEARTBEAT";

    private static final String CHANNEL = "listening";
    // BOOX firmware rejects app wake-ups unless the wake lock carries one of the
    // tags it reserves for hardware keys. Other devices ignore the tag.
    private static final String WAKE_TAG = "android.policy:WAKEKEY";
    private static final long HEARTBEAT_MS = 5 * 60 * 1000;
    private static final long PONG_TIMEOUT_MS = 10_000;
    private static final long MAX_MESSAGE_AGE_S = 600;
    private static final long MAX_RETRY_MS = 60_000;

    private final Handler handler = new Handler(Looper.getMainLooper());
    private volatile boolean running;
    private volatile RelaySocket socket;
    private volatile long lastReceived;
    private Thread thread;
    private PowerManager.WakeLock cpuLock;

    @Override
    public void onCreate() {
        super.onCreate();
        PowerManager power = getSystemService(PowerManager.class);
        cpuLock = power.newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "remotepage:heartbeat");
        cpuLock.setReferenceCounted(false);
        NotificationChannel channel =
                new NotificationChannel(CHANNEL, "Listening", NotificationManager.IMPORTANCE_MIN);
        getSystemService(NotificationManager.class).createNotificationChannel(channel);
    }

    @Override
    public int onStartCommand(Intent intent, int flags, int startId) {
        startForeground(1, new Notification.Builder(this, CHANNEL)
                .setSmallIcon(android.R.drawable.ic_lock_idle_alarm)
                .setContentTitle("Remote page waker")
                .setContentText("Listening for book messages")
                .setOngoing(true)
                .build());
        if (!Config.isSet(this)) {
            Config.setStatus(this, "Not set up");
            stopSelf();
            return START_NOT_STICKY;
        }
        // Keep the processor awake long enough to finish a check or a reconnect.
        cpuLock.acquire(30_000);
        if (thread == null || !thread.isAlive()) {
            running = true;
            thread = new Thread(this::listen, "relay");
            thread.start();
        } else if (intent != null && ACTION_HEARTBEAT.equals(intent.getAction())) {
            heartbeat();
        } else {
            // Settings may have changed: reconnect with the new ones.
            closeSocket();
            thread.interrupt();
        }
        scheduleHeartbeat();
        return START_STICKY;
    }

    @Override
    public void onDestroy() {
        running = false;
        closeSocket();
        if (thread != null) thread.interrupt();
        handler.removeCallbacksAndMessages(null);
        super.onDestroy();
    }

    @Override
    public IBinder onBind(Intent intent) {
        return null;
    }

    private void listen() {
        long retry = 2_000;
        while (running) {
            RelaySocket relay = new RelaySocket();
            try {
                long since = Config.prefs(this).getLong("last_time", 0);
                if (since == 0) {
                    since = System.currentTimeMillis() / 1000;
                    Config.prefs(this).edit().putLong("last_time", since).apply();
                }
                relay.connect(Config.server(this) + "/" + Config.topic(this) + "/ws?since=" + since);
                socket = relay;
                lastReceived = SystemClock.elapsedRealtime();
                retry = 2_000;
                Config.setStatus(this, "Connected since " + now());
                Log.i(TAG, "connected");
                while (running) {
                    String text = relay.read();
                    lastReceived = SystemClock.elapsedRealtime();
                    if (!"pong".equals(text)) onMessage(text);
                }
            } catch (Exception e) {
                Log.w(TAG, "disconnected: " + e);
                Config.setStatus(this, "Disconnected at " + now() + ": " + e.getMessage());
            } finally {
                socket = null;
                relay.close();
            }
            if (!running) break;
            try {
                Thread.sleep(retry);
            } catch (InterruptedException ignored) {
            }
            retry = Math.min(retry * 2, MAX_RETRY_MS);
        }
    }

    private void onMessage(String text) {
        long time;
        String id;
        try {
            JSONObject event = new JSONObject(text);
            time = event.getLong("time");
            id = event.optString("id");
        } catch (Exception e) {
            return;
        }
        // The relay replays recent messages on reconnect: skip ones already handled.
        long last = Config.prefs(this).getLong("last_time", 0);
        if (time < last) return;
        if (time == last && id.equals(Config.prefs(this).getString("last_id", ""))) return;
        Config.prefs(this).edit().putLong("last_time", time).putString("last_id", id).apply();
        if (System.currentTimeMillis() / 1000 - time > MAX_MESSAGE_AGE_S) return;
        Config.setStatus(this, "Woke the reader at " + now());
        Log.i(TAG, "message received, waking");
        wake();
    }

    /** Turns the screen on and brings KOReader to the front; its plugin opens the book. */
    @SuppressWarnings("deprecation")
    private void wake() {
        PowerManager power = getSystemService(PowerManager.class);
        power.newWakeLock(
                PowerManager.SCREEN_BRIGHT_WAKE_LOCK | PowerManager.ACQUIRE_CAUSES_WAKEUP,
                WAKE_TAG).acquire(10_000);
        startActivity(new Intent(this, WakeActivity.class).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK));
    }

    private void heartbeat() {
        final RelaySocket relay = socket;
        if (relay == null) {
            // Between retries: try again now rather than after the backoff.
            if (thread != null) thread.interrupt();
            return;
        }
        final long sent = SystemClock.elapsedRealtime();
        new Thread(() -> {
            try {
                relay.send("ping");
            } catch (Exception e) {
                relay.close();
            }
        }).start();
        handler.postDelayed(() -> {
            if (socket == relay && lastReceived < sent) {
                Log.w(TAG, "no reply to heartbeat, reconnecting");
                relay.close();
            }
        }, PONG_TIMEOUT_MS);
    }

    private void scheduleHeartbeat() {
        AlarmManager alarms = getSystemService(AlarmManager.class);
        PendingIntent intent = PendingIntent.getForegroundService(this, 0,
                new Intent(this, WakeService.class).setAction(ACTION_HEARTBEAT),
                PendingIntent.FLAG_UPDATE_CURRENT | PendingIntent.FLAG_IMMUTABLE);
        long at = SystemClock.elapsedRealtime() + HEARTBEAT_MS;
        try {
            alarms.setExactAndAllowWhileIdle(AlarmManager.ELAPSED_REALTIME_WAKEUP, at, intent);
        } catch (SecurityException e) {
            alarms.setAndAllowWhileIdle(AlarmManager.ELAPSED_REALTIME_WAKEUP, at, intent);
        }
    }

    private void closeSocket() {
        RelaySocket relay = socket;
        if (relay != null) relay.close();
    }

    private static String now() {
        return DateFormat.getTimeInstance(DateFormat.SHORT).format(new Date());
    }

    static void start(Context context) {
        context.startForegroundService(new Intent(context, WakeService.class));
    }
}
