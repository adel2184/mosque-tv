package sa.mosque.display;

import android.content.Context;
import android.net.ConnectivityManager;
import android.net.LinkAddress;
import android.net.LinkProperties;
import android.net.Network;
import android.net.NetworkCapabilities;
import android.net.NetworkRequest;
import android.os.Handler;
import android.os.Looper;
import android.os.SystemClock;
import android.util.JsonReader;
import android.util.JsonToken;
import org.json.JSONObject;
import java.io.IOException;
import java.io.InputStream;
import java.io.StringReader;
import java.net.Inet4Address;
import java.net.InetAddress;
import java.util.HashSet;
import java.util.concurrent.atomic.AtomicReference;

/** Android adapters for the limited LAN server. All JSON inspection runs on its socket worker. */
final class AndroidPhonePlatform implements LocalPhoneServer.Platform {
    private final Context context;
    private final Handler main = new Handler(Looper.getMainLooper());
    private final ConnectivityManager connectivity;
    private final AtomicReference<ConnectivityManager.NetworkCallback> watcher = new AtomicReference<>();
    private volatile boolean lanLost;

    AndroidPhonePlatform(Context context) {
        this.context = context.getApplicationContext();
        connectivity = this.context.getSystemService(ConnectivityManager.class);
    }
    public long now() { return SystemClock.elapsedRealtime(); }
    public void post(Runnable action) { main.post(action); }
    public void clearPending() {
        main.removeCallbacksAndMessages(null);
        closeLan();
    }
    public boolean lanAvailable() { return !lanLost && watcher.get() != null; }

    // A private IPv4 address alone does not identify a LAN. The active network is
    // preferred, but an offline Wi-Fi or Ethernet LAN may have no default route.
    @SuppressWarnings("deprecation")
    String watchLan() throws IOException {
        if (connectivity == null) throw new IOException("No connectivity service");
        Network preferred = connectivity.getActiveNetwork();
        String ip = watchIfLocal(preferred);
        if (ip != null) return ip;
        for (Network network : connectivity.getAllNetworks()) {
            if (network.equals(preferred)) continue;
            ip = watchIfLocal(network);
            if (ip != null) return ip;
        }
        throw new IOException("No local Wi-Fi or Ethernet address");
    }

    private String watchIfLocal(Network network) throws IOException {
        if (network == null) return null;
        NetworkCapabilities caps = connectivity.getNetworkCapabilities(network);
        if (caps == null || !caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_NOT_VPN)
                || !(caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI)
                || caps.hasTransport(NetworkCapabilities.TRANSPORT_ETHERNET))) return null;
        LinkProperties links = connectivity.getLinkProperties(network);
        if (links == null) return null;
        for (LinkAddress link : links.getLinkAddresses()) {
            InetAddress address = link.getAddress();
            if (!(address instanceof Inet4Address) || !address.isSiteLocalAddress()) continue;
            NetworkRequest request = new NetworkRequest.Builder()
                    .addTransportType(NetworkCapabilities.TRANSPORT_WIFI)
                    .addTransportType(NetworkCapabilities.TRANSPORT_ETHERNET)
                    .addCapability(NetworkCapabilities.NET_CAPABILITY_NOT_VPN).build();
            ConnectivityManager.NetworkCallback callback = new ConnectivityManager.NetworkCallback() {
                @Override public void onLost(Network lost) {
                    if (network.equals(lost)) lanLost = true;
                }
                @Override public void onLinkPropertiesChanged(Network changed, LinkProperties properties) {
                    if (network.equals(changed) && !containsAddress(properties, address)) lanLost = true;
                }
            };
            connectivity.registerNetworkCallback(request, callback);
            watcher.set(callback);
            // Cover a disconnect between the initial lookup and callback registration.
            if (!containsAddress(connectivity.getLinkProperties(network), address)) throw new IOException("LAN changed");
            return address.getHostAddress();
        }
        return null;
    }

    private static boolean containsAddress(LinkProperties links, InetAddress address) {
        if (links == null) return false;
        for (LinkAddress link : links.getLinkAddresses()) if (address.equals(link.getAddress())) return true;
        return false;
    }

    void closeLan() {
        ConnectivityManager.NetworkCallback callback = watcher.getAndSet(null);
        if (callback != null) {
            try { connectivity.unregisterNetworkCallback(callback); }
            catch (RuntimeException ignored) { /* The system may already have removed this callback. */ }
        }
    }
    public InputStream openPage() throws IOException { return context.getAssets().open("phone.html"); }

    public String base64(byte[] digest) { return android.util.Base64.encodeToString(digest, android.util.Base64.NO_WRAP); }

    public String command(String json, String field) throws IOException {
        try (JsonReader reader = new JsonReader(new StringReader(json))) {
            reader.beginObject();
            if (!field.equals(reader.nextName()) || reader.peek() != JsonToken.STRING) throw new IOException("command");
            String value = reader.nextString();
            reader.endObject();
            if (reader.peek() != JsonToken.END_DOCUMENT) throw new IOException("trailing JSON");
            return value;
        }
    }

    public boolean validSettings(String json) {
        try (JsonReader reader = new JsonReader(new StringReader(json))) {
            if (reader.peek() != JsonToken.BEGIN_OBJECT) return false;
            readValue(reader, 0);
            return reader.peek() == JsonToken.END_DOCUMENT;
        } catch (IOException | RuntimeException invalid) { return false; }
    }

    // The phone sends one bounded JSON object. Reject ambiguous keys, malformed JSON and
    // excessive nesting before forwarding anything to the WebView's settings schema.
    private void readValue(JsonReader reader, int depth) throws IOException {
        if (depth > 16) throw new IOException("depth");
        switch (reader.peek()) {
            case BEGIN_OBJECT:
                HashSet<String> keys = new HashSet<>();
                reader.beginObject();
                while (reader.hasNext()) {
                    String key = reader.nextName();
                    if (key.length() > 96 || !keys.add(key)) throw new IOException("key");
                    readValue(reader, depth + 1);
                }
                reader.endObject(); break;
            case BEGIN_ARRAY:
                reader.beginArray();
                while (reader.hasNext()) readValue(reader, depth + 1);
                reader.endArray(); break;
            case STRING: case NUMBER: case BOOLEAN: case NULL:
                reader.skipValue(); break;
            default: throw new IOException("value");
        }
    }

    public int responseStatus(String json) {
        try {
            JSONObject result = new JSONObject(json);
            if (Boolean.TRUE.equals(result.opt("ok"))) return 200;
            switch (result.optString("error")) {
                case "conflict": case "stale": return 409;
                case "invalid": case "schedule": return 400;
                case "expired": return 403;
                default: return 503;
            }
        } catch (org.json.JSONException ignored) { return 503; }
    }
}
