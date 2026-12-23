package com.fyp.mesh.orchestrator;

import com.fyp.mesh.orchestrator.RunModels.*;
import jakarta.validation.Valid;
import org.springframework.http.HttpStatus;
import org.springframework.http.MediaType;
import org.springframework.http.ResponseEntity;
import org.springframework.web.bind.annotation.*;
import org.springframework.web.servlet.mvc.method.annotation.SseEmitter;

@RestController
@RequestMapping("/api")
public class OrchestratorController {

    private final RunOrchestratorService service;

    public OrchestratorController(RunOrchestratorService service) {
        this.service = service;
    }

    @GetMapping("/health")
    public HealthResponse health() {
        return service.getHealth();
    }

    @GetMapping("/mesh/status")
    public MeshStatusResponse meshStatus() {
        return service.getMeshStatus();
    }

    @GetMapping("/runs/active")
    public ActiveRunResponse activeRun() {
        return service.getActiveRun();
    }

    @PostMapping("/runs")
    public ResponseEntity<StartRunResponse> startRun(@Valid @RequestBody StartRunRequest request) {
        return ResponseEntity.status(HttpStatus.ACCEPTED).body(service.startRun(request));
    }

    @GetMapping(path = "/runs/{runId}/stream", produces = MediaType.TEXT_EVENT_STREAM_VALUE)
    public SseEmitter streamRun(@PathVariable String runId) {
        return service.subscribe(runId);
    }

    @PostMapping("/runs/{runId}/stop")
    public StopRunResponse stopRun(@PathVariable String runId) {
        return service.stopRun(runId);
    }

    @GetMapping(path = "/runs", produces = MediaType.APPLICATION_JSON_VALUE)
    public String listRuns() {
        return service.listRunsJson();
    }

    @GetMapping(path = "/runs/{runId}", produces = MediaType.APPLICATION_JSON_VALUE)
    public String getRunEvidence(@PathVariable String runId) {
        return service.getRunEvidenceJson(runId);
    }
}
