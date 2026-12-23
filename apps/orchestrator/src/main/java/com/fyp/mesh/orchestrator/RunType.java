package com.fyp.mesh.orchestrator;

public enum RunType {
    PREFLIGHT("preflight.sh"),
    REHEARSAL("rehearsal.sh"),
    RESTORE("restore.sh");

    private final String scriptName;

    RunType(String scriptName) {
        this.scriptName = scriptName;
    }

    public String scriptName() {
        return scriptName;
    }
}
