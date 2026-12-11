package org.booxremotepage.waker;

import java.io.ByteArrayOutputStream;
import java.io.DataInputStream;
import java.io.EOFException;
import java.io.IOException;
import java.io.OutputStream;
import java.net.InetSocketAddress;
import java.net.Socket;
import java.net.URI;
import java.nio.charset.StandardCharsets;
import java.security.SecureRandom;
import java.util.Base64;

import javax.net.ssl.HttpsURLConnection;
import javax.net.ssl.SSLSocket;
import javax.net.ssl.SSLSocketFactory;

/** A minimal WebSocket client: text frames in, short text frames out. */
final class RelaySocket {
    private static final int CONNECT_TIMEOUT_MS = 20_000;
    private static final int MAX_FRAME_BYTES = 64 * 1024;

    private final SecureRandom random = new SecureRandom();
    private Socket socket;
    private DataInputStream in;
    private OutputStream out;

    /** Connects to an http(s) URL and upgrades the connection. */
    void connect(String url) throws IOException {
        URI uri = URI.create(url);
        boolean tls = !"http".equalsIgnoreCase(uri.getScheme());
        String host = uri.getHost();
        int port = uri.getPort() > 0 ? uri.getPort() : (tls ? 443 : 80);

        Socket plain = new Socket();
        plain.connect(new InetSocketAddress(host, port), CONNECT_TIMEOUT_MS);
        plain.setSoTimeout(CONNECT_TIMEOUT_MS);
        if (tls) {
            SSLSocket secure = (SSLSocket) ((SSLSocketFactory) SSLSocketFactory.getDefault())
                    .createSocket(plain, host, port, true);
            secure.startHandshake();
            if (!HttpsURLConnection.getDefaultHostnameVerifier().verify(host, secure.getSession())) {
                secure.close();
                throw new IOException("certificate does not match " + host);
            }
            socket = secure;
        } else {
            socket = plain;
        }
        in = new DataInputStream(socket.getInputStream());
        out = socket.getOutputStream();

        byte[] key = new byte[16];
        random.nextBytes(key);
        String path = uri.getRawPath() + (uri.getRawQuery() != null ? "?" + uri.getRawQuery() : "");
        String request = "GET " + path + " HTTP/1.1\r\n"
                + "Host: " + host + (uri.getPort() > 0 ? ":" + uri.getPort() : "") + "\r\n"
                + "Upgrade: websocket\r\n"
                + "Connection: Upgrade\r\n"
                + "Sec-WebSocket-Key: " + Base64.getEncoder().encodeToString(key) + "\r\n"
                + "Sec-WebSocket-Version: 13\r\n"
                + "User-Agent: remotepage-waker\r\n\r\n";
        out.write(request.getBytes(StandardCharsets.US_ASCII));
        out.flush();

        String status = readLine();
        if (!status.startsWith("HTTP/1.1 101")) {
            close();
            throw new IOException("relay refused the connection: " + status);
        }
        while (!readLine().isEmpty()) {
            // Skip the response headers.
        }
        // From here on a read blocks until the relay sends something.
        socket.setSoTimeout(0);
    }

    private String readLine() throws IOException {
        ByteArrayOutputStream line = new ByteArrayOutputStream();
        while (true) {
            int b = in.read();
            if (b < 0) throw new EOFException();
            if (b == '\n') break;
            if (b != '\r') line.write(b);
            if (line.size() > 8192) throw new IOException("header too long");
        }
        return line.toString("US-ASCII");
    }

    /** Blocks until the next text message. Answers pings; throws when the relay closes. */
    String read() throws IOException {
        ByteArrayOutputStream message = new ByteArrayOutputStream();
        while (true) {
            int first = in.readUnsignedByte();
            int second = in.readUnsignedByte();
            int opcode = first & 0x0F;
            long length = second & 0x7F;
            if (length == 126) length = in.readUnsignedShort();
            else if (length == 127) length = in.readLong();
            if (length < 0 || length > MAX_FRAME_BYTES) throw new IOException("frame too large");
            byte[] mask = null;
            if ((second & 0x80) != 0) {
                mask = new byte[4];
                in.readFully(mask);
            }
            byte[] payload = new byte[(int) length];
            in.readFully(payload);
            if (mask != null) {
                for (int i = 0; i < payload.length; i++) payload[i] ^= mask[i % 4];
            }
            if (opcode == 0x8) throw new EOFException("relay closed the connection");
            if (opcode == 0x9) {
                write(0xA, payload);
                continue;
            }
            if (opcode == 0xA) continue;
            if (message.size() + payload.length > MAX_FRAME_BYTES) throw new IOException("message too large");
            message.write(payload);
            if ((first & 0x80) != 0) return message.toString("UTF-8");
        }
    }

    void send(String text) throws IOException {
        write(0x1, text.getBytes(StandardCharsets.UTF_8));
    }

    private synchronized void write(int opcode, byte[] payload) throws IOException {
        if (payload.length > 125) throw new IOException("outgoing frame too large");
        OutputStream stream = out;
        if (stream == null) throw new IOException("not connected");
        byte[] mask = new byte[4];
        random.nextBytes(mask);
        byte[] frame = new byte[6 + payload.length];
        frame[0] = (byte) (0x80 | opcode);
        frame[1] = (byte) (0x80 | payload.length);
        System.arraycopy(mask, 0, frame, 2, 4);
        for (int i = 0; i < payload.length; i++) frame[6 + i] = (byte) (payload[i] ^ mask[i % 4]);
        stream.write(frame);
        stream.flush();
    }

    /** Safe to call from any thread; a blocked read() then throws. */
    void close() {
        Socket s = socket;
        if (s != null) {
            try {
                s.close();
            } catch (IOException ignored) {
            }
        }
    }
}
