import java.io.*;
import java.nio.charset.StandardCharsets;
import java.nio.file.*;
import java.security.*;
import java.security.interfaces.EdECPublicKey;
import java.util.*;

// 在本地签署更新文件。签名内容须与 lib/core/updater/update_signature.dart 一致。
class LocalUpdate {
    static final Base64.Encoder BASE64 = Base64.getEncoder();

    static byte[] message(Path file) throws Exception {
        MessageDigest md = MessageDigest.getInstance("SHA-256");
        try (var stream = new DigestInputStream(Files.newInputStream(file), md)) {
            stream.transferTo(OutputStream.nullOutputStream());
        }
        String hash = HexFormat.of().formatHex(md.digest());
        return ("AllOne-v1\n" + file.getFileName() + "\n" + Files.size(file) + "\n" + hash + "\n")
                .getBytes(StandardCharsets.UTF_8);
    }

    static String publicKey(KeyStore store) throws Exception {
        var pub = (EdECPublicKey)store.getCertificate("updates").getPublicKey();
        byte[] der = pub.getEncoded();
        if (!pub.getParams().getName().equals("Ed25519") || der.length != 44)
            throw new GeneralSecurityException("Wrong key type");
        return BASE64.encodeToString(Arrays.copyOfRange(der, 12, 44));
    }

    static void backup(KeyStore ks, char[] srcPass, Path dest, char[] password) throws Exception {
        var target = KeyStore.getInstance("PKCS12");
        target.load(null, password);
        for (String alias : List.of("updates","allone-v2")) {
            target.setKeyEntry(alias, ks.getKey(alias, srcPass), password, ks.getCertificateChain(alias));
        }
        try (var out = Files.newOutputStream(dest, StandardOpenOption.CREATE_NEW)) {
            target.store(out, password);
        }
        var check = KeyStore.getInstance(dest.toFile(), password);
        for (String alias : List.of("updates","allone-v2")) {
            if (!ks.getCertificate(alias).equals(check.getCertificate(alias)) ||
                !MessageDigest.isEqual(ks.getKey(alias,srcPass).getEncoded(), check.getKey(alias,password).getEncoded()))
                throw new GeneralSecurityException("Failed to verify backup");
        }
        System.out.println("Backup verified (2 keys).");
    }

    public static void main(String[] args) throws Exception {
        char[] pass = System.getenv("ALLONE_LOCAL_PASS").toCharArray();
        var ks = KeyStore.getInstance(new File(args[1]),pass);
        String pub = publicKey(ks);
        if (args[0].equals("info")) {
            System.out.println(pub);
            System.out.println(HexFormat.of().formatHex(MessageDigest.getInstance("SHA-256")
                .digest(ks.getCertificate("allone-v2").getEncoded())));
            return;
        }
        if (!pub.equals(Files.readString(Path.of(args[2])).strip()))
            throw new GeneralSecurityException("Update key mismatch");
        if (args[0].equals("backup") && args.length==4) {
            var console = Objects.requireNonNull(System.console(),"Use a local terminal");
            char[] one = console.readPassword("New backup password (16+ ASCII characters): ");
            char[] two = console.readPassword("Confirm password: ");
            if (one.length<16 || !Arrays.equals(one,two)) throw new IllegalArgumentException("Check password");
            for(char c:one) if(c<32 || c>126) throw new IllegalArgumentException("Use printable ASCII");
            try {
                backup(ks,pass,Path.of(args[3]),one);
            } finally { Arrays.fill(one,'\0'); Arrays.fill(two,'\0'); }
            return;
        }
        if (!args[0].equals("sign") || args.length<4) throw new IllegalArgumentException();
        var key = (PrivateKey)ks.getKey("updates",pass);
        for (int i=3;i<args.length;i++) {
            Path file = Path.of(args[i]);
            Path output = Path.of(args[i]+".sig");
            var sig = Signature.getInstance("Ed25519");
            sig.initSign(key);
            sig.update(message(file));
            Files.writeString(output,BASE64.encodeToString(sig.sign()),StandardOpenOption.CREATE_NEW);
            sig.initVerify(ks.getCertificate("updates").getPublicKey());
            sig.update(message(file));
            if (!sig.verify(Base64.getDecoder().decode(Files.readString(output))))
                throw new GeneralSecurityException("Signature failed");
            System.out.println("Verified "+file.getFileName());
        }
    }
}
