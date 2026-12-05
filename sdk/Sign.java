import com.android.apksig.ApkSigner;
import com.android.apksig.KeyConfig;

import java.io.File;
import java.security.KeyStore;
import java.security.PrivateKey;
import java.security.cert.Certificate;
import java.security.cert.X509Certificate;
import java.util.ArrayList;
import java.util.Collections;
import java.util.Enumeration;
import java.util.List;

// 使用官方签名 API 和 JDK 密码提供者。
public class Sign {
    public static void main(String[] args) throws Exception {
        boolean release = args.length == 4;
        char[] storePass = release ? password("ANDROID_STORE_PASSWORD")
            : "android".toCharArray();
        String keyPassword = release ? System.getenv("ANDROID_KEY_PASSWORD") : null;
        char[] keyPass = keyPassword == null || keyPassword.isEmpty()
            ? storePass : keyPassword.toCharArray();
        KeyStore store = KeyStore.getInstance(new File(args[2]), storePass);
        String alias = release ? releaseAlias(store) : "androiddebugkey";
        PrivateKey key = (PrivateKey) store.getKey(alias, keyPass);
        List<X509Certificate> certificates = new ArrayList<>();
        for (Certificate certificate : store.getCertificateChain(alias)) {
            certificates.add((X509Certificate) certificate);
        }
        ApkSigner.SignerConfig signer = new ApkSigner.SignerConfig.Builder(
            "ZhuYu", new KeyConfig.Jca(key), certificates).build();
        // 官方签名库根据 Manifest 的最低 API 选择签名方案。
        new ApkSigner.Builder(Collections.singletonList(signer))
            .setInputApk(new File(args[0]))
            .setOutputApk(new File(args[1]))
            .setV4SigningEnabled(false)
            .build().sign();
    }

    private static char[] password(String name) {
        String value = System.getenv(name);
        if (value == null || value.isEmpty()) {
            throw new IllegalArgumentException("Missing " + name);
        }
        return value.toCharArray();
    }

    private static String releaseAlias(KeyStore store) throws Exception {
        String alias = null;
        Enumeration<String> names = store.aliases();
        while (names.hasMoreElements()) {
            String name = names.nextElement();
            if (store.getCertificateChain(name) == null) continue;
            if (alias != null) {
                throw new IllegalArgumentException("Expected one signing key");
            }
            alias = name;
        }
        if (alias == null) {
            throw new IllegalArgumentException("No signing key in keystore");
        }
        return alias;
    }
}
