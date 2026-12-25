package com.fyp.clustermesh;

import org.apache.kafka.clients.consumer.ConsumerConfig;
import org.apache.kafka.clients.consumer.ConsumerRecord;
import org.apache.kafka.clients.consumer.ConsumerRecords;
import org.apache.kafka.clients.consumer.KafkaConsumer;
import org.apache.kafka.clients.producer.KafkaProducer;
import org.apache.kafka.clients.producer.ProducerConfig;
import org.apache.kafka.clients.producer.ProducerRecord;
import org.apache.kafka.common.serialization.StringDeserializer;
import org.apache.kafka.common.serialization.StringSerializer;

import java.io.BufferedWriter;
import java.io.IOException;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.nio.file.StandardOpenOption;
import java.time.Duration;
import java.time.Instant;
import java.util.ArrayList;
import java.util.Collections;
import java.util.HashMap;
import java.util.HashSet;
import java.util.List;
import java.util.Locale;
import java.util.Map;
import java.util.Properties;
import java.util.Set;
import java.util.concurrent.atomic.AtomicInteger;
import java.util.regex.Matcher;
import java.util.regex.Pattern;

public final class KafkaClientApp {

    private static final Pattern RUN_ID_PATTERN = Pattern.compile("\"run_id\"\\s*:\\s*\"([^\"]+)\"");
    private static final Pattern MSG_ID_PATTERN = Pattern.compile("\"msg_id\"\\s*:\\s*(\\d+)");
    private static final Pattern SENT_UTC_PATTERN = Pattern.compile("\"sent_utc\"\\s*:\\s*\"([^\"]+)\"");

    public static void main(String[] args) throws Exception {
        Map<String, String> opts = parseArgs(args);
        String mode = require(opts, "mode");
        switch (mode) {
            case "producer" -> runProducer(opts);
            case "consumer" -> runConsumer(opts);
            default -> throw new IllegalArgumentException("Unsupported --mode: " + mode + " (expected producer|consumer)");
        }
    }

    private static void runProducer(Map<String, String> opts) throws Exception {
        String bootstrap = require(opts, "bootstrap");
        String topic = opts.getOrDefault("topic", "rq3-records");
        String runId = require(opts, "run-id");
        int count = Integer.parseInt(opts.getOrDefault("count", "60"));
        long intervalMs = Long.parseLong(opts.getOrDefault("interval-ms", "500"));
        String acks = opts.getOrDefault("acks", "all");
        int deliveryTimeoutMs = Integer.parseInt(opts.getOrDefault("delivery-timeout-ms", "10000"));
        int requestTimeoutMs = Integer.parseInt(opts.getOrDefault("request-timeout-ms", "5000"));
        int maxBlockMs = Integer.parseInt(opts.getOrDefault("max-block-ms", "5000"));
        String clientId = opts.getOrDefault("client-id", "fyp-producer-" + runId);
        Path ledgerPath = Path.of(require(opts, "ledger"));

        if (ledgerPath.getParent() != null) {
            Files.createDirectories(ledgerPath.getParent());
        }

        Properties props = new Properties();
        props.put(ProducerConfig.BOOTSTRAP_SERVERS_CONFIG, bootstrap);
        props.put(ProducerConfig.CLIENT_ID_CONFIG, clientId);
        props.put(ProducerConfig.KEY_SERIALIZER_CLASS_CONFIG, StringSerializer.class.getName());
        props.put(ProducerConfig.VALUE_SERIALIZER_CLASS_CONFIG, StringSerializer.class.getName());
        props.put(ProducerConfig.ACKS_CONFIG, acks);
        props.put(ProducerConfig.ENABLE_IDEMPOTENCE_CONFIG, "true");
        props.put(ProducerConfig.LINGER_MS_CONFIG, "0");
        props.put(ProducerConfig.DELIVERY_TIMEOUT_MS_CONFIG, String.valueOf(deliveryTimeoutMs));
        props.put(ProducerConfig.REQUEST_TIMEOUT_MS_CONFIG, String.valueOf(requestTimeoutMs));
        props.put(ProducerConfig.MAX_BLOCK_MS_CONFIG, String.valueOf(maxBlockMs));

        AtomicInteger sentCount = new AtomicInteger(0);
        AtomicInteger ackedCount = new AtomicInteger(0);
        AtomicInteger errorCount = new AtomicInteger(0);
        List<Double> ackLatenciesMs = Collections.synchronizedList(new ArrayList<>());
        Object writeLock = new Object();

        long startWallMs = System.currentTimeMillis();
        long startMonoNs = System.nanoTime();

        try (BufferedWriter writer = Files.newBufferedWriter(
                ledgerPath, StandardCharsets.UTF_8,
                StandardOpenOption.CREATE, StandardOpenOption.TRUNCATE_EXISTING);
             KafkaProducer<String, String> producer = new KafkaProducer<>(props)) {

            for (int msgId = 1; msgId <= count; msgId++) {
                long targetNs = startMonoNs + (msgId - 1L) * intervalMs * 1_000_000L;
                long sleepNs = targetNs - System.nanoTime();
                if (sleepNs > 0) {
                    Thread.sleep(sleepNs / 1_000_000L, (int) (sleepNs % 1_000_000L));
                }

                final int currentId = msgId;
                final String sentUtc = Instant.now().toString();
                final long sendMonoNs = System.nanoTime();
                final long sendEpochMs = System.currentTimeMillis();
                String key = runId + ":" + currentId;
                String payload = String.format(
                        Locale.ROOT,
                        "{\"run_id\":\"%s\",\"msg_id\":%d,\"sent_utc\":\"%s\",\"sent_epoch_ms\":%d,\"sent_mono_ns\":%d}",
                        escapeJson(runId), currentId, sentUtc, sendEpochMs, sendMonoNs
                );

                sentCount.incrementAndGet();
                writeLine(writer, writeLock, String.format(
                        Locale.ROOT,
                        "{\"event\":\"sent\",\"run_id\":\"%s\",\"msg_id\":%d,\"utc\":\"%s\",\"epoch_ms\":%d,\"mono_ns\":%d}",
                        escapeJson(runId), currentId, sentUtc, sendEpochMs, sendMonoNs
                ));

                ProducerRecord<String, String> record = new ProducerRecord<>(topic, key, payload);
                try {
                    producer.send(record, (metadata, ex) -> {
                        long doneMonoNs = System.nanoTime();
                        long doneEpochMs = System.currentTimeMillis();
                        String doneUtc = Instant.now().toString();
                        double latencyMs = (doneMonoNs - sendMonoNs) / 1_000_000.0;
                        if (ex == null) {
                            ackedCount.incrementAndGet();
                            ackLatenciesMs.add(latencyMs);
                            writeLineQuiet(writer, writeLock, String.format(
                                    Locale.ROOT,
                                    "{\"event\":\"acked\",\"run_id\":\"%s\",\"msg_id\":%d,\"utc\":\"%s\",\"epoch_ms\":%d,\"mono_ns\":%d,\"ack_ms\":%.3f,\"partition\":%d,\"offset\":%d}",
                                    escapeJson(runId), currentId, doneUtc, doneEpochMs, doneMonoNs, latencyMs,
                                    metadata.partition(), metadata.offset()
                            ));
                        } else {
                            errorCount.incrementAndGet();
                            writeLineQuiet(writer, writeLock, String.format(
                                    Locale.ROOT,
                                    "{\"event\":\"error\",\"stage\":\"callback\",\"run_id\":\"%s\",\"msg_id\":%d,\"utc\":\"%s\",\"epoch_ms\":%d,\"mono_ns\":%d,\"elapsed_ms\":%.3f,\"error_class\":\"%s\",\"error_msg\":\"%s\"}",
                                    escapeJson(runId), currentId, doneUtc, doneEpochMs, doneMonoNs, latencyMs,
                                    escapeJson(ex.getClass().getSimpleName()), escapeJson(String.valueOf(ex.getMessage()))
                            ));
                        }
                    });
                } catch (Exception ex) {
                    long doneMonoNs = System.nanoTime();
                    long doneEpochMs = System.currentTimeMillis();
                    String doneUtc = Instant.now().toString();
                    double latencyMs = (doneMonoNs - sendMonoNs) / 1_000_000.0;
                    errorCount.incrementAndGet();
                    writeLine(writer, writeLock, String.format(
                            Locale.ROOT,
                            "{\"event\":\"error\",\"stage\":\"send_block\",\"run_id\":\"%s\",\"msg_id\":%d,\"utc\":\"%s\",\"epoch_ms\":%d,\"mono_ns\":%d,\"elapsed_ms\":%.3f,\"error_class\":\"%s\",\"error_msg\":\"%s\"}",
                            escapeJson(runId), currentId, doneUtc, doneEpochMs, doneMonoNs, latencyMs,
                            escapeJson(ex.getClass().getSimpleName()), escapeJson(String.valueOf(ex.getMessage()))
                    ));
                }
            }

            producer.flush();
            synchronized (writeLock) {
                writer.flush();
            }
        }

        double totalSec = (System.currentTimeMillis() - startWallMs) / 1000.0;
        List<Double> sorted = new ArrayList<>(ackLatenciesMs);
        Collections.sort(sorted);
        double p50 = percentile(sorted, 50.0);
        double p95 = percentile(sorted, 95.0);
        double max = sorted.isEmpty() ? 0.0 : sorted.get(sorted.size() - 1);

        System.out.printf(
                Locale.ROOT,
                "{\"mode\":\"producer\",\"run_id\":\"%s\",\"topic\":\"%s\",\"sent\":%d,\"acked\":%d,\"errors\":%d,\"p50_ack_ms\":%.3f,\"p95_ack_ms\":%.3f,\"max_ack_ms\":%.3f,\"duration_sec\":%.3f,\"ledger\":\"%s\"}%n",
                escapeJson(runId), escapeJson(topic), sentCount.get(), ackedCount.get(), errorCount.get(),
                p50, p95, max, totalSec, escapeJson(ledgerPath.toString())
        );
    }

    private static void runConsumer(Map<String, String> opts) throws Exception {
        String bootstrap = require(opts, "bootstrap");
        String topic = opts.getOrDefault("topic", "rq3-records");
        String runId = require(opts, "run-id");
        String groupId = opts.getOrDefault("group-id", "fyp-validator-" + runId);
        int expectedCount = Integer.parseInt(opts.getOrDefault("expected-count", "0"));
        int idleTimeoutSec = Integer.parseInt(opts.getOrDefault("idle-timeout-sec", "15"));
        int maxDurationSec = Integer.parseInt(opts.getOrDefault("max-duration-sec", "300"));
        Path ledgerPath = Path.of(require(opts, "ledger"));

        if (ledgerPath.getParent() != null) {
            Files.createDirectories(ledgerPath.getParent());
        }

        Properties props = new Properties();
        props.put(ConsumerConfig.BOOTSTRAP_SERVERS_CONFIG, bootstrap);
        props.put(ConsumerConfig.GROUP_ID_CONFIG, groupId);
        props.put(ConsumerConfig.KEY_DESERIALIZER_CLASS_CONFIG, StringDeserializer.class.getName());
        props.put(ConsumerConfig.VALUE_DESERIALIZER_CLASS_CONFIG, StringDeserializer.class.getName());
        props.put(ConsumerConfig.AUTO_OFFSET_RESET_CONFIG, "earliest");
        props.put(ConsumerConfig.ENABLE_AUTO_COMMIT_CONFIG, "false");

        int consumedTotal = 0;
        Set<Integer> uniqueIds = new HashSet<>();
        long startMs = System.currentTimeMillis();
        long lastMatchMs = startMs;

        try (BufferedWriter writer = Files.newBufferedWriter(
                ledgerPath, StandardCharsets.UTF_8,
                StandardOpenOption.CREATE, StandardOpenOption.TRUNCATE_EXISTING);
             KafkaConsumer<String, String> consumer = new KafkaConsumer<>(props)) {

            consumer.subscribe(Collections.singletonList(topic));

            while (true) {
                long nowMs = System.currentTimeMillis();
                if ((nowMs - startMs) >= maxDurationSec * 1000L) {
                    break;
                }
                if ((nowMs - lastMatchMs) >= idleTimeoutSec * 1000L) {
                    break;
                }
                if (expectedCount > 0 && uniqueIds.size() >= expectedCount) {
                    break;
                }

                ConsumerRecords<String, String> records = consumer.poll(Duration.ofMillis(500));
                for (ConsumerRecord<String, String> rec : records) {
                    String val = rec.value();
                    if (val == null) {
                        continue;
                    }
                    String recRunId = extractGroup(RUN_ID_PATTERN, val);
                    if (!runId.equals(recRunId)) {
                        continue;
                    }
                    String msgIdStr = extractGroup(MSG_ID_PATTERN, val);
                    if (msgIdStr == null) {
                        continue;
                    }
                    int msgId = Integer.parseInt(msgIdStr);
                    String sentUtc = extractGroup(SENT_UTC_PATTERN, val);
                    long recvEpochMs = System.currentTimeMillis();
                    String recvUtc = Instant.now().toString();
                    long kafkaTsMs = rec.timestamp();
                    long e2eMs = recvEpochMs - kafkaTsMs;

                    consumedTotal++;
                    uniqueIds.add(msgId);
                    lastMatchMs = recvEpochMs;

                    writer.write(String.format(
                            Locale.ROOT,
                            "{\"event\":\"consumed\",\"run_id\":\"%s\",\"msg_id\":%d,\"partition\":%d,\"offset\":%d,\"sent_utc\":\"%s\",\"consumed_utc\":\"%s\",\"kafka_ts_ms\":%d,\"recv_epoch_ms\":%d,\"e2e_ms\":%d}%n",
                            escapeJson(runId), msgId, rec.partition(), rec.offset(),
                            escapeJson(sentUtc == null ? "" : sentUtc), recvUtc,
                            kafkaTsMs, recvEpochMs, e2eMs
                    ));
                }
                writer.flush();
            }
        }

        double totalSec = (System.currentTimeMillis() - startMs) / 1000.0;
        System.out.printf(
                Locale.ROOT,
                "{\"mode\":\"consumer\",\"run_id\":\"%s\",\"topic\":\"%s\",\"consumed_total\":%d,\"unique_ids\":%d,\"expected_count\":%d,\"duration_sec\":%.3f,\"ledger\":\"%s\"}%n",
                escapeJson(runId), escapeJson(topic), consumedTotal, uniqueIds.size(), expectedCount,
                totalSec, escapeJson(ledgerPath.toString())
        );
    }

    private static Map<String, String> parseArgs(String[] args) {
        Map<String, String> map = new HashMap<>();
        for (int i = 0; i < args.length; i++) {
            String arg = args[i];
            if (arg.startsWith("--")) {
                String key = arg.substring(2);
                int eq = key.indexOf('=');
                if (eq > 0) {
                    map.put(key.substring(0, eq), key.substring(eq + 1));
                } else if (i + 1 < args.length) {
                    map.put(key, args[++i]);
                } else {
                    map.put(key, "true");
                }
            }
        }
        return map;
    }

    private static String require(Map<String, String> opts, String key) {
        String val = opts.get(key);
        if (val == null || val.isBlank()) {
            throw new IllegalArgumentException("Missing required flag --" + key);
        }
        return val;
    }

    private static String extractGroup(Pattern p, String input) {
        Matcher m = p.matcher(input);
        return m.find() ? m.group(1) : null;
    }

    private static void writeLine(BufferedWriter writer, Object lock, String line) throws IOException {
        synchronized (lock) {
            writer.write(line);
            writer.newLine();
            writer.flush();
        }
    }

    private static void writeLineQuiet(BufferedWriter writer, Object lock, String line) {
        try {
            writeLine(writer, lock, line);
        } catch (IOException e) {
            System.err.println("Ledger write failed: " + e.getMessage());
        }
    }

    private static double percentile(List<Double> sorted, double pct) {
        if (sorted.isEmpty()) {
            return 0.0;
        }
        int idx = (int) Math.ceil((pct / 100.0) * sorted.size()) - 1;
        idx = Math.max(0, Math.min(idx, sorted.size() - 1));
        return sorted.get(idx);
    }

    private static String escapeJson(String s) {
        if (s == null) {
            return "";
        }
        return s.replace("\\", "\\\\")
                .replace("\"", "\\\"")
                .replace("\n", "\\n")
                .replace("\r", "\\r");
    }
}
