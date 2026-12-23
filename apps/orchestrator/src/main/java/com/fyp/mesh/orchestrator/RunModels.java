package com.fyp.mesh.orchestrator;

import jakarta.validation.constraints.NotNull;
import jakarta.validation.constraints.Pattern;
import jakarta.validation.constraints.Size;

public final class RunModels {

    private RunModels() {}

    public record StartRunRequest(
        @NotNull RunType type,
        @Size(max = 40)
        @Pattern(regexp = "^([a-fA-F0-9]{7,40}|unknown)?$")
        String gitSha,
        @Size(max = 80)
        @Pattern(regexp = "^(none|sha256:[a-fA-F0-9]{64})?$")
        String imageDigest
    ) {}

    public record StartRunResponse(
        String runId,
        String type,
        String status,
        String startedUtc,
        String streamUrl
    ) {}

    public record StopRunResponse(String runId, String status) {}

    public record ActiveRunResponse(String activeRunId) {}

    public record HealthResponse(
        String status,
        String hostname,
        String utcNow,
        String ntpOffset,
        String activeRunId
    ) {}

    public record MeshStatusResponse(
        boolean connected,
        int remoteBackends,
        String checkedUtc,
        String rawSummary
    ) {}
}
