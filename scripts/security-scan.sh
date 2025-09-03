#!/usr/bin/env bash
# scripts/security-scan.sh
#
# Security scanning script for ceph-notifications project
# Performs vulnerability scanning, dependency checks, and security linting
#
# Requirements:
#   - docker (for container scanning)
#   - go (for dependency scanning)
#   - trivy (optional, for enhanced container scanning)
#   - gosec (optional, for Go security analysis)
#
# Usage:
#   ./scripts/security-scan.sh all
#   ./scripts/security-scan.sh deps
#   ./scripts/security-scan.sh container
#   ./scripts/security-scan.sh dockerfile
#   ./scripts/security-scan.sh code
#
set -euo pipefail

# Colors for output
c_reset=$'\033[0m'
c_green=$'\033[32m'
c_yellow=$'\033[33m'
c_red=$'\033[31m'
c_blue=$'\033[34m'

log() { echo "${c_blue}[INFO]${c_reset} $*"; }
warn() { echo "${c_yellow}[WARN]${c_reset} $*"; }
err() { echo "${c_red}[ERR ]${c_reset} $*" >&2; }
ok() { echo "${c_green}[ OK ]${c_reset} $*"; }

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
IMAGE_NAME="${IMAGE_NAME:-ceph-notifications:local}"
SEVERITY_THRESHOLD="${SEVERITY_THRESHOLD:-HIGH}"

# Check if a command exists
has_cmd() {
  command -v "$1" >/dev/null 2>&1
}

# Scan Go dependencies for known vulnerabilities
scan_go_dependencies() {
  log "Scanning Go dependencies for vulnerabilities..."

  cd "${REPO_ROOT}"

  if has_cmd govulncheck; then
    log "Running govulncheck..."
    if govulncheck ./...; then
      ok "No known vulnerabilities found in Go dependencies"
    else
      err "Vulnerabilities found in Go dependencies"
      return 1
    fi
  else
    warn "govulncheck not found. Install with: go install golang.org/x/vuln/cmd/govulncheck@latest"

    # Fallback: check go.mod for outdated dependencies
    log "Checking for outdated Go modules..."
    go list -u -m all | grep -E '\[.*\]' || ok "All Go modules appear up to date"
  fi

  # Check for direct dependencies with known issues
  log "Analyzing go.mod for potential security issues..."
  if [ -f go.mod ]; then
    # Basic checks for common vulnerable patterns
    if grep -E "(gopkg\.in/yaml\.v2|github\.com/gorilla/websocket)" go.mod; then
      warn "Found dependencies that may have known vulnerabilities. Review carefully."
    fi
  fi
}

# Scan container image for vulnerabilities
scan_container_image() {
  log "Scanning container image: ${IMAGE_NAME}"

  if has_cmd trivy; then
    log "Running Trivy container scan..."
    if trivy image --severity "${SEVERITY_THRESHOLD},CRITICAL" --no-progress "${IMAGE_NAME}"; then
      ok "Container scan completed"
    else
      err "Container vulnerabilities found"
      return 1
    fi
  elif has_cmd docker; then
    log "Running Docker Scout scan (if available)..."
    if docker scout quickview "${IMAGE_NAME}" 2>/dev/null || true; then
      docker scout cves "${IMAGE_NAME}" 2>/dev/null || warn "Docker Scout not available or failed"
    else
      warn "Docker Scout not available. Consider installing Trivy for vulnerability scanning."
    fi
  else
    err "Neither Trivy nor Docker available for container scanning"
    return 1
  fi
}

# Lint Dockerfile for security best practices
scan_dockerfile() {
  log "Scanning Dockerfile for security best practices..."

  local dockerfile="${REPO_ROOT}/Dockerfile"
  if [ ! -f "$dockerfile" ]; then
    err "Dockerfile not found"
    return 1
  fi

  local issues=0

  # Check for non-root user
  if grep -q "USER.*root" "$dockerfile" && ! grep -q "USER nonroot" "$dockerfile"; then
    err "Dockerfile should run as non-root user"
    ((issues++))
  elif ! grep -q "USER" "$dockerfile"; then
    err "Dockerfile should specify a USER instruction"
    ((issues++))
  else
    ok "Dockerfile uses non-root user"
  fi

  # Check for specific version tags
  if grep -E "FROM.*:latest" "$dockerfile"; then
    err "Dockerfile uses :latest tag (pin to specific versions)"
    ((issues++))
  else
    ok "Dockerfile uses pinned image versions"
  fi

  # Check for secret exposure (exclude comments and environment variable declarations)
  if grep -iE "(password|secret|key|token)" "$dockerfile" | grep -v "ENV.*=" | grep -v "^#"; then
    warn "Potential secrets found in Dockerfile"
    ((issues++))
  fi

  # Check for minimal base image
  if grep -q "distroless\|scratch\|alpine" "$dockerfile"; then
    ok "Dockerfile uses minimal base image"
  else
    warn "Consider using a minimal base image (distroless, alpine, scratch)"
  fi

  # Check for COPY vs ADD
  if grep -q "^ADD " "$dockerfile"; then
    warn "Consider using COPY instead of ADD for security"
    ((issues++))
  fi

  # Check for health check
  if grep -q "HEALTHCHECK" "$dockerfile"; then
    ok "Dockerfile includes health check"
  else
    warn "Consider adding HEALTHCHECK instruction"
  fi

  if [ $issues -eq 0 ]; then
    ok "Dockerfile security scan passed"
    return 0
  else
    err "Dockerfile security scan found $issues issues"
    return 1
  fi
}

# Scan Go code for security issues
scan_go_code() {
  log "Scanning Go code for security issues..."

  cd "${REPO_ROOT}"

  if has_cmd gosec; then
    log "Running gosec security scanner..."
    if gosec -severity medium -confidence medium -quiet ./...; then
      ok "No security issues found in Go code"
    else
      err "Security issues found in Go code"
      return 1
    fi
  else
    warn "gosec not found. Install with: go install github.com/securecodewarrior/gosec/v2/cmd/gosec@latest"

    # Basic manual checks
    log "Performing basic security checks..."
    local issues=0

    # Check for potential SQL injection patterns
    if grep -r "fmt\.Sprintf.*%s" --include="*.go" .; then
      warn "Found fmt.Sprintf with %s - potential SQL injection risk"
      ((issues++))
    fi

    # Check for hardcoded credentials
    if grep -rE "(password|secret|key|token)\s*[:=]\s*[\"'][^\"']{8,}" --include="*.go" . | grep -v "_test.go"; then
      err "Potential hardcoded credentials found"
      ((issues++))
    fi

    # Check for unsafe random usage
    if grep -r "math/rand" --include="*.go" . | grep -v "crypto/rand"; then
      warn "Found math/rand usage - use crypto/rand for security-sensitive operations"
      ((issues++))
    fi

    # Check for unsafe HTTP usage
    if grep -r "http\.DefaultClient\|http\.Get\|http\.Post" --include="*.go" .; then
      warn "Found default HTTP client usage - consider custom client with timeouts"
      ((issues++))
    fi

    if [ $issues -eq 0 ]; then
      ok "Basic Go code security checks passed"
    else
      warn "Found $issues potential security issues in Go code"
    fi
  fi
}

# Generate security report
generate_report() {
  local report_file="${REPO_ROOT}/security-report.txt"
  log "Generating security report: $report_file"

  {
    echo "# Security Scan Report"
    echo "Generated: $(date -u +"%Y-%m-%d %H:%M:%S UTC")"
    echo "Repository: $(basename "$REPO_ROOT")"
    echo "Image: $IMAGE_NAME"
    echo "Severity Threshold: $SEVERITY_THRESHOLD"
    echo ""

    echo "## Scan Summary"
    echo "- Go Dependencies: $(scan_go_dependencies >/dev/null 2>&1 && echo "PASS" || echo "FAIL")"
    echo "- Container Image: $(scan_container_image >/dev/null 2>&1 && echo "PASS" || echo "FAIL")"
    echo "- Dockerfile: $(scan_dockerfile >/dev/null 2>&1 && echo "PASS" || echo "FAIL")"
    echo "- Go Code: $(scan_go_code >/dev/null 2>&1 && echo "PASS" || echo "FAIL")"
    echo ""

    echo "## Recommendations"
    echo "- Keep dependencies updated regularly"
    echo "- Use dependabot or similar for automated updates"
    echo "- Scan images before deployment"
    echo "- Follow OWASP Go security practices"
    echo "- Enable security headers in production"
    echo "- Use TLS for all external communications"
    echo "- Implement proper authentication and authorization"
    echo "- Monitor for security advisories"

  } >"$report_file"

  ok "Security report saved to: $report_file"
}

# Build image if it doesn't exist
ensure_image() {
  if ! docker image inspect "$IMAGE_NAME" >/dev/null 2>&1; then
    log "Image $IMAGE_NAME not found, building..."
    cd "${REPO_ROOT}"
    docker build -t "$IMAGE_NAME" .
  fi
}

# Main function
main() {
  local command="${1:-help}"
  local exit_code=0

  case "$command" in
  all)
    log "Running comprehensive security scan..."
    scan_go_dependencies || exit_code=1
    ensure_image
    scan_container_image || exit_code=1
    scan_dockerfile || exit_code=1
    scan_go_code || exit_code=1
    generate_report
    ;;
  deps | dependencies)
    scan_go_dependencies || exit_code=1
    ;;
  container | image)
    ensure_image
    scan_container_image || exit_code=1
    ;;
  dockerfile | docker)
    scan_dockerfile || exit_code=1
    ;;
  code | gosec)
    scan_go_code || exit_code=1
    ;;
  report)
    generate_report
    ;;
  help | --help | -h)
    cat <<EOF
Usage: $0 <command>

Commands:
  all                Run all security scans
  deps               Scan Go dependencies
  container          Scan container image
  dockerfile         Lint Dockerfile for security
  code               Scan Go code for security issues
  report             Generate security report
  help               Show this help

Environment variables:
  IMAGE_NAME         Container image to scan (default: ceph-notifications:local)
  SEVERITY_THRESHOLD Minimum severity to report (default: HIGH)

Examples:
  $0 all
  IMAGE_NAME=myapp:latest $0 container
  SEVERITY_THRESHOLD=MEDIUM $0 all
EOF
    ;;
  *)
    err "Unknown command: $command"
    echo "Run '$0 help' for usage information"
    exit 1
    ;;
  esac

  if [ $exit_code -eq 0 ]; then
    ok "Security scan completed successfully"
  else
    err "Security scan completed with issues"
  fi

  exit $exit_code
}

# Install security tools if requested
install_tools() {
  log "Installing security scanning tools..."

  if ! has_cmd govulncheck; then
    log "Installing govulncheck..."
    go install golang.org/x/vuln/cmd/govulncheck@latest
  fi

  if ! has_cmd gosec; then
    log "Installing gosec..."
    go install github.com/securecodewarrior/gosec/v2/cmd/gosec@latest
  fi

  if ! has_cmd trivy; then
    warn "Trivy not found. Install from: https://aquasecurity.github.io/trivy/"
  fi

  ok "Tool installation completed"
}

# Handle special install command
if [ "${1:-}" = "install-tools" ]; then
  install_tools
  exit 0
fi

main "$@"
