package org.booxremotepage.waker;

import android.Manifest;
import android.app.Activity;
import android.content.Intent;
import android.os.Build;
import android.os.Bundle;
import android.provider.Settings;
import android.text.InputType;
import android.widget.Button;
import android.widget.EditText;
import android.widget.LinearLayout;
import android.widget.TextView;

/**
 * Settings screen. Also accepts the values from adb:
 * am start -n org.booxremotepage.waker/.SetupActivity --es server URL --es topic TOPIC
 */
public class SetupActivity extends Activity {
    private EditText server;
    private EditText topic;
    private TextView status;

    @Override
    protected void onCreate(Bundle state) {
        super.onCreate(state);
        int pad = (int) (16 * getResources().getDisplayMetrics().density);
        LinearLayout layout = new LinearLayout(this);
        layout.setOrientation(LinearLayout.VERTICAL);
        layout.setPadding(pad, pad, pad, pad);

        server = field(layout, "Relay address (https://…workers.dev)", Config.server(this));
        topic = field(layout, "Topic", Config.topic(this));

        Button save = new Button(this);
        save.setText("Save and start listening");
        save.setOnClickListener(v -> saveAndStart());
        layout.addView(save);

        status = new TextView(this);
        status.setPadding(0, pad, 0, 0);
        layout.addView(status);
        setContentView(layout);

        if (Build.VERSION.SDK_INT >= 33) {
            requestPermissions(new String[] {Manifest.permission.POST_NOTIFICATIONS}, 1);
        }
        applyIntent(getIntent());
    }

    @Override
    protected void onNewIntent(Intent intent) {
        super.onNewIntent(intent);
        applyIntent(intent);
    }

    @Override
    protected void onResume() {
        super.onResume();
        showStatus();
    }

    private EditText field(LinearLayout layout, String label, String value) {
        TextView caption = new TextView(this);
        caption.setText(label);
        layout.addView(caption);
        EditText edit = new EditText(this);
        edit.setSingleLine(true);
        edit.setInputType(InputType.TYPE_CLASS_TEXT | InputType.TYPE_TEXT_VARIATION_URI);
        edit.setText(value);
        layout.addView(edit);
        return edit;
    }

    private void applyIntent(Intent intent) {
        String newServer = intent.getStringExtra("server");
        String newTopic = intent.getStringExtra("topic");
        if (newServer != null && newTopic != null) {
            server.setText(newServer);
            topic.setText(newTopic);
            saveAndStart();
        } else if (Config.isSet(this)) {
            WakeService.start(this);
        }
    }

    private void saveAndStart() {
        Config.save(this, server.getText().toString(), topic.getText().toString());
        if (Config.isSet(this)) WakeService.start(this);
        status.postDelayed(this::showStatus, 3000);
        showStatus();
    }

    private void showStatus() {
        StringBuilder text = new StringBuilder("Status: ").append(Config.status(this));
        if (!Settings.canDrawOverlays(this)) {
            text.append("\n\nNot allowed to open KOReader from the background yet. From a computer run:\n"
                    + "adb shell appops set org.booxremotepage.waker SYSTEM_ALERT_WINDOW allow");
        }
        status.setText(text);
    }
}
