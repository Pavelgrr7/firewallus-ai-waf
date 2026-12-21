---
name: sec-audit
description: >-
  Run a shift-left DevSecOps security audit on the Firewallus AI WAF repository
  (git secrets via gitleaks, Dockerfile and docker-compose IaC via trivy config/hadolint,
  SAST via semgrep/bandit, dependency and image CVE scanning via trivy, and optional
  OWASP ZAP DAST) using scripts/sec-audit.sh. Use before git push, before releases,
  or whenever the user asks for a security audit or pre-push check.
---

# Firewallus Pre-Push Security Audit (`sec-audit`)

Use [scripts/sec-audit.sh](../../../scripts/sec-audit.sh) to run automated shift-left security checks before pushing changes to `firewallus-ai-waf`.

## Repository Layout

- Compose file: `docker-compose.yml` (plus `docker-compose.dev.yml`, `docker-compose.ci.yml`, `docker-compose.test.yml`)
- Service Dockerfiles:
  - `ktor-service/Dockerfile` (Kotlin / Ktor Gateway)
  - `spring-backend/Dockerfile` (Spring Boot Admin Backend)
  - `ai-module/Dockerfile` (Python / FastAPI ML Service)
  - `notification-service/Dockerfile` (Python Alerting Worker)
  - `admin-frontend/Dockerfile` (TypeScript / React Dashboard)

## Procedure

1. **Choose the scope based on what changed:**
   - Fast pre-commit check (working-tree secrets, cached Trivy DB/checks, skips large ML dataset dirs):
     ```bash
     bash ./scripts/sec-audit.sh . --mode auto --fast --skip-dirs ai-module/data -c ./docker-compose.yml
     ```
   - Full pre-push static + IaC + dependency check (includes full git history secret scan):
     ```bash
     bash ./scripts/sec-audit.sh . --mode auto --skip-dirs ai-module/data -c ./docker-compose.yml
     ```
   - On Windows without local scanners installed, force Docker mode (Trivy DB and checks bundle are cached in the `sec-audit-trivy-cache` Docker volume):
     ```bash
     bash ./scripts/sec-audit.sh . --mode docker --fast --skip-dirs ai-module/data -c ./docker-compose.yml
     ```
   - When a specific service `Dockerfile` or dependencies changed, pass `-f` and `--build` (or `-i <existing-image>`):
     ```bash
     bash ./scripts/sec-audit.sh ./ai-module -f ./ai-module/Dockerfile --build -i firewallus-ai:audit
     ```
   - When a dynamic baseline check (OWASP ZAP) is explicitly requested against a running local endpoint:
     ```bash
     bash ./scripts/sec-audit.sh . -c ./docker-compose.yml --dast-url http://127.0.0.1:<port>
     ```
     Add `--dast-up` only if the stack is not already running (the script tears down compose automatically on exit).

2. **Inspect the generated reports:**
   - Read `sec-audit-reports/<timestamp>/summary.md`.
   - For every stage marked `FAIL` or `WARN`, read the corresponding detailed report (`01-gitleaks.txt`, `02-iac-trivy-config.txt`, `02-hadolint.txt`, `03-sast.txt`, `03-trivy-fs.txt`, `04-trivy-image.txt`, `05-zap-console.txt`).

3. **Triage findings with WAF context:**
   - **Real blockers (do NOT push):** exposed real credentials/API keys/Telegram tokens/JWT secrets, SAST findings in production code (`ktor-service/`, `spring-backend/`, `ai-module/`, `notification-service/`, `admin-frontend/`), or fixable `HIGH`/`CRITICAL` CVEs in dependencies or images.
   - **Expected WAF test artifacts:** attack payloads (SQLi/XSS strings) or synthetic test tokens strictly inside `tests/` or WAF signature datasets may trigger false positives — verify they are not real secrets or executable vulnerabilities before treating them as non-blocking (and recommend `.gitleaksignore` if noisy).

4. **Verify & clean up:**
   - Summarize results per stage (`PASS` / `WARN` / `FAIL`) with exact file paths, line numbers, or CVE IDs.
   - If any blocker failed, propose and apply fixes (after confirmation if non-trivial), then re-run `scripts/sec-audit.sh` to confirm `OVERALL RESULT: PASS`.
   - Ensure `sec-audit-reports/` is ignored by `.gitignore` and not staged for commit.
