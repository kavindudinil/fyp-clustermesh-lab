package com.fyp.mesh.orchestrator;

import com.fyp.mesh.orchestrator.RunModels.*;
import java.io.BufferedReader;
import java.io.IOException;
import java.io.InputStreamReader;
import java.net.InetAddress;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.time.Instant;
import java.time.ZoneOffset;
import java.time.format.DateTimeFormatter;
import java.util.ArrayList;
import java.util.Comparator;
import java.util.List;
import java.util.concurrent.ConcurrentHashMap;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicLong;
import java.util.concurrent.atomic.AtomicReference;
import java.util.regex.Matcher;
import java.util.regex.Pattern;
import java.util.stream.Stream;
import org.springframework.beans.factory.DisposableBean;
import org.springframework.beans.factory.annotation.Value;
import org.springframework.http.HttpStatus;
import org.springframework.stereotype.Service;
import org.springframework.web.server.ResponseStatusException;
import org.springframework.web.servlet.mvc.method.annotation.SseEmitter;

@Service
public class RunOrchestratorService implements DisposableBean {

    private static final Pattern SAFE_RUN_ID = Pattern.compile("^[a-zA-Z0-9_-]{3,80}$");
    private static final Pattern BACKEND_COUNT = Pattern.compile("=> 10\\.20\\.");
    private static final DateTimeFormatter RUN_ID_FMT =
        DateTimeFormatter.ofPattern("yyyyMMdd-HHmmss").withZone(ZoneOffset.UTC);

    private final Path scriptsDir;
    private final Path evidenceDir;
    private final ExecutorService executor = Executors.newVirtualThreadPerTaskExecutor();
    private final AtomicReference<String> activeRunId = new AtomicReference<>();
    private final ConcurrentHashMap<String, RunSession> sessions = new ConcurrentHashMap<>();

    public RunOrchestratorService(
        @Value("${fyp.scripts-dir}") String scriptsDir,
        @Value("${fyp.evidence-dir}") String evidenceDir
    ) {
        this.scriptsDir = Path.of(scriptsDir).toAbsolutePath().normalize();
        this.evidenceDir = Path.of(evidenceDir).toAbsolutePath().normalize();
    }

    public HealthResponse getHealth() {
        String host = resolveHostname();
        String ntp = runQuickCommand(List.of("chronyc", "tracking"), 3);
        String offset = "unknown";
        for (String line : ntp.split("\\R")) {
            if (line.startsWith("System time")) {
                int idx = line.indexOf(':');
                offset = idx >= 0 ? line.substring(idx + 1).trim() : line.trim();
                break;
            }
        }
        return new HealthResponse("UP", host, Instant.now().toString(), offset, activeRunId.get());
    }

    public MeshStatusResponse getMeshStatus() {
        String cmOut = runQuickCommand(List.of("cilium", "clustermesh", "status", "--wait=false"), 10);
        boolean connected = cmOut.contains("2/2 connected");

        String backendCmd =
            "cilium_pod=$(kubectl -n kube-system get pod -l k8s-app=cilium " +
            "--field-selector spec.nodeName=cluster-a-worker -o jsonpath='{.items[0].metadata.name}' 2>/dev/null) && " +
            "echo_ip=$(kubectl -n fyp-mesh get svc echo-tls -o jsonpath='{.spec.clusterIP}' 2>/dev/null) && " +
            "kubectl -n kube-system exec \"$cilium_pod\" -- cilium-dbg service list 2>/dev/null | " +
            "awk -v ip=\"$echo_ip:8443\" '$0 ~ ip {p=1; print; next} p && /=>/ && $0 !~ /ClusterIP|NodePort|LoadBalancer|HostPort/ {print; next} p {p=0}'";
        String svcOut = runQuickCommand(List.of("bash", "-c", backendCmd), 10);
        int count = 0;
        Matcher m = BACKEND_COUNT.matcher(svcOut);
        while (m.find()) {
            count++;
        }

        String summary = connected ? "cluster-b 2/2 connected" : "peering check degraded";
        return new MeshStatusResponse(connected, count, Instant.now().toString(), summary);
    }

    public ActiveRunResponse getActiveRun() {
        return new ActiveRunResponse(activeRunId.get());
    }

    public StartRunResponse startRun(StartRunRequest request) {
        RunType type = request.type();
        String gitSha = (request.gitSha() == null || request.gitSha().isBlank()) ? "unknown" : request.gitSha();
        String imageDigest =
            (request.imageDigest() == null || request.imageDigest().isBlank()) ? "none" : request.imageDigest();

        Path scriptPath = scriptsDir.resolve(type.scriptName()).normalize();
        if (!scriptPath.startsWith(scriptsDir) || !Files.isExecutable(scriptPath)) {
            throw new ResponseStatusException(
                HttpStatus.INTERNAL_SERVER_ERROR,
                "Allowlisted script missing or not executable: " + type.scriptName()
            );
        }

        String startedUtc = Instant.now().toString();
        String runId = type.name().toLowerCase() + "-" + RUN_ID_FMT.format(Instant.now());

        if (!activeRunId.compareAndSet(null, runId)) {
            throw new ResponseStatusException(
                HttpStatus.CONFLICT,
                "Another run is already active: " + activeRunId.get()
            );
        }

        RunSession session = new RunSession(runId);
        sessions.put(runId, session);
        pruneSessionsIfNeeded();

        executor.submit(() -> executeRun(session, scriptPath, gitSha, imageDigest));

        return new StartRunResponse(runId, type.name(), "RUNNING", startedUtc, "/api/runs/" + runId + "/stream");
    }

    public SseEmitter subscribe(String runId) {
        RunSession session = sessions.get(runId);
        if (session == null) {
            throw new ResponseStatusException(HttpStatus.NOT_FOUND, "No active or buffered session for " + runId);
        }

        SseEmitter emitter = new SseEmitter(600_000L);
        Runnable remove = () -> session.emitters.remove(emitter);
        emitter.onCompletion(remove);
        emitter.onTimeout(remove);
        emitter.onError(ex -> remove.run());

        synchronized (session) {
            for (BufferedEvent ev : session.history) {
                try {
                    emitter.send(
                        SseEmitter.event()
                            .id(String.valueOf(ev.id()))
                            .name(ev.name())
                            .data(ev.jsonData())
                    );
                } catch (IOException ex) {
                    emitter.completeWithError(ex);
                    return emitter;
                }
            }
            if (session.finished) {
                emitter.complete();
                return emitter;
            }
            session.emitters.add(emitter);
        }
        return emitter;
    }

    public StopRunResponse stopRun(String runId) {
        if (!runId.equals(activeRunId.get())) {
            throw new ResponseStatusException(HttpStatus.CONFLICT, "Run is not currently active: " + runId);
        }
        RunSession session = sessions.get(runId);
        if (session != null && session.process != null && session.process.isAlive()) {
            session.stopRequested = true;
            session.process.descendants().forEach(ProcessHandle::destroy);
            session.process.destroy();
            return new StopRunResponse(runId, "STOPPING");
        }
        return new StopRunResponse(runId, "NOT_RUNNING");
    }

    public String listRunsJson() {
        if (!Files.isDirectory(evidenceDir)) {
            return "{\"runs\":[]}";
        }
        List<String> items = new ArrayList<>();
        try (Stream<Path> paths = Files.list(evidenceDir)) {
            List<Path> sorted = paths
                .filter(p -> p.toString().endsWith(".json") && Files.isRegularFile(p))
                .sorted(Comparator.comparingLong(this::lastModifiedMillis).reversed())
                .limit(50)
                .toList();

            for (Path p : sorted) {
                if (Files.size(p) > 2_000_000L) continue;
                String content = Files.readString(p, StandardCharsets.UTF_8).trim();
                if (content.startsWith("{") && content.endsWith("}")) {
                    items.add(content);
                }
            }
        } catch (IOException ex) {
            throw new ResponseStatusException(HttpStatus.INTERNAL_SERVER_ERROR, "Failed to list evidence directory");
        }
        return "{\"runs\":[" + String.join(",", items) + "]}";
    }

    public String getRunEvidenceJson(String runId) {
        if (!SAFE_RUN_ID.matcher(runId).matches()) {
            throw new ResponseStatusException(HttpStatus.BAD_REQUEST, "Invalid runId format");
        }
        Path file = evidenceDir.resolve(runId + ".json").normalize();
        if (!file.startsWith(evidenceDir) || !Files.isRegularFile(file)) {
            throw new ResponseStatusException(HttpStatus.NOT_FOUND, "Run evidence not found: " + runId);
        }
        try {
            return Files.readString(file, StandardCharsets.UTF_8);
        } catch (IOException ex) {
            throw new ResponseStatusException(HttpStatus.INTERNAL_SERVER_ERROR, "Failed to read run evidence");
        }
    }

    private void executeRun(RunSession session, Path scriptPath, String gitSha, String imageDigest) {
        int exitCode = -1;
        try {
            Files.createDirectories(evidenceDir);
            ProcessBuilder pb = new ProcessBuilder(
                "bash", scriptPath.toString(), session.runId, gitSha, imageDigest, evidenceDir.toString()
            );
            pb.redirectErrorStream(true);
            Process process = pb.start();
            session.process = process;

            emit(
                session,
                "run_event",
                "{\"type\":\"started\",\"run_id\":\"" + esc(session.runId) +
                "\",\"utc\":\"" + esc(Instant.now().toString()) + "\"}"
            );

            try (BufferedReader reader =
                     new BufferedReader(new InputStreamReader(process.getInputStream(), StandardCharsets.UTF_8))) {
                String line;
                while ((line = reader.readLine()) != null) {
                    if (line.startsWith("EVENT:")) {
                        emit(session, "run_event", line.substring(6));
                    } else {
                        String logJson =
                            "{\"type\":\"log\",\"utc\":\"" + esc(Instant.now().toString()) +
                            "\",\"line\":\"" + esc(line) + "\"}";
                        emit(session, "log", logJson);
                    }
                }
            }
            exitCode = process.waitFor();
        } catch (Exception ex) {
            String errJson =
                "{\"type\":\"error\",\"utc\":\"" + esc(Instant.now().toString()) +
                "\",\"message\":\"" + esc(ex.getMessage()) + "\"}";
            emit(session, "log", errJson);
        } finally {
            String terminalEvent = (exitCode == 0 && !session.stopRequested) ? "run_complete" : "run_failed";
            String status = session.stopRequested ? "STOPPED" : (exitCode == 0 ? "PASS" : "FAIL");
            String doneJson =
                "{\"type\":\"done\",\"run_id\":\"" + esc(session.runId) +
                "\",\"status\":\"" + status +
                "\",\"exit_code\":" + exitCode +
                ",\"utc\":\"" + esc(Instant.now().toString()) + "\"}";
            finish(session, terminalEvent, doneJson);
            activeRunId.compareAndSet(session.runId, null);
        }
    }

    private void emit(RunSession session, String name, String jsonData) {
        List<SseEmitter> dead = new ArrayList<>();
        synchronized (session) {
            long id = session.seq.incrementAndGet();
            BufferedEvent ev = new BufferedEvent(id, name, jsonData);
            session.history.add(ev);
            for (SseEmitter emitter : session.emitters) {
                try {
                    emitter.send(SseEmitter.event().id(String.valueOf(id)).name(name).data(jsonData));
                } catch (IOException | IllegalStateException ex) {
                    dead.add(emitter);
                }
            }
            session.emitters.removeAll(dead);
        }
    }

    private void finish(RunSession session, String terminalName, String doneJson) {
        List<SseEmitter> toComplete;
        synchronized (session) {
            long id = session.seq.incrementAndGet();
            session.history.add(new BufferedEvent(id, terminalName, doneJson));
            toComplete = new ArrayList<>(session.emitters);
            session.emitters.clear();
            session.finished = true;
            for (SseEmitter emitter : toComplete) {
                try {
                    emitter.send(SseEmitter.event().id(String.valueOf(id)).name(terminalName).data(doneJson));
                } catch (IOException | IllegalStateException ignored) {}
            }
        }
        for (SseEmitter emitter : toComplete) {
            try {
                emitter.complete();
            } catch (IllegalStateException ignored) {}
        }
    }

    private String runQuickCommand(List<String> cmd, int timeoutSec) {
        try {
            ProcessBuilder pb = new ProcessBuilder(cmd);
            pb.redirectErrorStream(true);
            Process p = pb.start();
            String output = new String(p.getInputStream().readAllBytes(), StandardCharsets.UTF_8);
            if (!p.waitFor(timeoutSec, TimeUnit.SECONDS)) {
                p.destroyForcibly();
                return "timeout";
            }
            return output.trim();
        } catch (Exception ex) {
            return "error: " + ex.getMessage();
        }
    }

    private long lastModifiedMillis(Path p) {
        try {
            return Files.getLastModifiedTime(p).toMillis();
        } catch (IOException ex) {
            return 0L;
        }
    }

    private void pruneSessionsIfNeeded() {
        if (sessions.size() <= 40) return;
        sessions.entrySet().removeIf(e -> e.getValue().finished && !e.getKey().equals(activeRunId.get()));
    }

    private static String resolveHostname() {
        try {
            return InetAddress.getLocalHost().getHostName();
        } catch (Exception ex) {
            String env = System.getenv("HOSTNAME");
            return env != null ? env : "cluster-a-cp";
        }
    }

    private static String esc(String s) {
        if (s == null) return "";
        StringBuilder sb = new StringBuilder(s.length() + 8);
        for (int i = 0; i < s.length(); i++) {
            char c = s.charAt(i);
            switch (c) {
                case '\\' -> sb.append("\\\\");
                case '"' -> sb.append("\\\"");
                case '\n' -> sb.append("\\n");
                case '\r' -> sb.append("\\r");
                case '\t' -> sb.append("\\t");
                default -> {
                    if (c < 0x20) sb.append(String.format("\\u%04x", (int) c));
                    else sb.append(c);
                }
            }
        }
        return sb.toString();
    }

    @Override
    public void destroy() {
        executor.shutdownNow();
    }

    private record BufferedEvent(long id, String name, String jsonData) {}

    private static final class RunSession {
        final String runId;
        final AtomicLong seq = new AtomicLong(0);
        final List<BufferedEvent> history = new ArrayList<>();
        final List<SseEmitter> emitters = new ArrayList<>();
        volatile Process process;
        volatile boolean finished;
        volatile boolean stopRequested;

        RunSession(String runId) {
            this.runId = runId;
        }
    }
}
