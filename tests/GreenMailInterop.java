import com.icegreen.greenmail.util.GreenMail;
import com.icegreen.greenmail.util.ServerSetup;

// Run the Nim client against an in-memory server bound only to loopback.
class GreenMailInterop {
    public static void main(String[] args) throws Exception {
        var server = new GreenMail(new ServerSetup[] {
            new ServerSetup(0, "127.0.0.1", "smtps"),
            new ServerSetup(0, "127.0.0.1", "imaps"),
            new ServerSetup(0, "127.0.0.1", "pop3s")
        });
        int status;
        try {
            server.start();
            server.setUser("blocking@example.test", "blocking", "test-password");
            server.setUser("async@example.test", "async", "test-password");
            var client = new ProcessBuilder(args[0]).inheritIO();
            var env = client.environment();
            env.put("GREENMAIL_CA", args[1]);
            env.put("GREENMAIL_SMTP", Integer.toString(server.getSmtps().getPort()));
            env.put("GREENMAIL_IMAP", Integer.toString(server.getImaps().getPort()));
            env.put("GREENMAIL_POP3", Integer.toString(server.getPop3s().getPort()));
            status = client.start().waitFor();
        } finally {
            server.stop();
        }
        System.exit(status);
    }
}
