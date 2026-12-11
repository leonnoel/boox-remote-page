package org.booxremotepage.waker;

import android.content.Context;
import android.content.SharedPreferences;

/** Relay address, topic and the time of the last message acted on. */
final class Config {
    static final String KOREADER = "org.koreader.launcher";

    private Config() {}

    static SharedPreferences prefs(Context context) {
        return context.getSharedPreferences("waker", Context.MODE_PRIVATE);
    }

    static String server(Context context) {
        return prefs(context).getString("server", "");
    }

    static String topic(Context context) {
        return prefs(context).getString("topic", "");
    }

    static boolean isSet(Context context) {
        return !server(context).isEmpty() && !topic(context).isEmpty();
    }

    static void save(Context context, String server, String topic) {
        server = server.trim();
        while (server.endsWith("/")) server = server.substring(0, server.length() - 1);
        prefs(context).edit().putString("server", server).putString("topic", topic.trim()).apply();
    }

    static String status(Context context) {
        return prefs(context).getString("status", "Not started");
    }

    static void setStatus(Context context, String status) {
        prefs(context).edit().putString("status", status).apply();
    }
}
