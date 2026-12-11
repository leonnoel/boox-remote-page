package org.booxremotepage.waker;

import android.app.Activity;
import android.app.KeyguardManager;
import android.content.ComponentName;
import android.content.Intent;
import android.os.Bundle;
import android.os.Handler;
import android.os.Looper;
import android.util.Log;

/** Invisible activity that lights the screen, clears the lock screen, then hands over to KOReader. */
public class WakeActivity extends Activity {
    private static final long DISMISS_TIMEOUT_MS = 3000;
    private boolean launched;

    @Override
    protected void onCreate(Bundle state) {
        super.onCreate(state);
        setTurnScreenOn(true);
        setShowWhenLocked(true);
        KeyguardManager keyguard = getSystemService(KeyguardManager.class);
        if (!keyguard.isKeyguardLocked()) {
            openKoreader();
            return;
        }
        // KOReader stays stopped behind the lock screen, so clear that first.
        // This only works without a PIN or password; with one, the device asks for it.
        keyguard.requestDismissKeyguard(this, new KeyguardManager.KeyguardDismissCallback() {
            @Override
            public void onDismissSucceeded() {
                openKoreader();
            }

            @Override
            public void onDismissCancelled() {
                openKoreader();
            }

            @Override
            public void onDismissError() {
                openKoreader();
            }
        });
        new Handler(Looper.getMainLooper()).postDelayed(this::openKoreader, DISMISS_TIMEOUT_MS);
    }

    private void openKoreader() {
        if (launched) return;
        launched = true;
        Intent koreader = new Intent(Intent.ACTION_MAIN)
                .addCategory(Intent.CATEGORY_LAUNCHER)
                .setComponent(new ComponentName(Config.KOREADER, Config.KOREADER + ".MainActivity"))
                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK | Intent.FLAG_ACTIVITY_RESET_TASK_IF_NEEDED);
        try {
            startActivity(koreader);
        } catch (Exception e) {
            Log.w(WakeService.TAG, "could not open KOReader: " + e);
        }
        finish();
    }
}
