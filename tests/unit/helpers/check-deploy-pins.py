"""Offline policy check for component deployment inputs."""
import re
import sys
from pathlib import Path

errors = []
for path in Path(sys.argv[1]).glob('*/deploy.sh'):
    text = path.read_text()
    for number, line in enumerate(text.splitlines(), 1):
        if ':latest' in line:
            errors.append(f'{path}:{number}: floating latest tag')
        if re.match(r'\s*image:', line) and not re.search(r'@sha256:[0-9a-f]{64}\s*$', line):
            errors.append(f'{path}:{number}: container image needs a digest')
        if re.search(r'\b(?:pip3?|python(?:3(?:\.[0-9]+)?)?\s+-m\s+pip)\s+install\b', line):
            # The sole local-wheel install is downloaded at ==MCP_PROXY_VERSION
            # and verified with MCP_PROXY_SHA256 before this line (runtime tests).
            local_wheel = path.parent.name == 'mcp' and line.strip() == '/opt/mcp-proxy/bin/pip install --quiet --force-reinstall "${proxy_wheel}" "mcp-proxy==${MCP_PROXY_VERSION}"'
            if not local_wheel and not re.search(r'==[0-9]+\.[0-9]+\.[0-9]+(?:\s|["\x27]|$)', line):
                errors.append(f'{path}:{number}: unpinned pip install')
    if path.parent.name == 'mcp':
        if not re.search(r'readonly MCP_PROXY_VERSION="[0-9]+\.[0-9]+\.[0-9]+"', text):
            errors.append(f'{path}: exact proxy version missing')
        if not re.search(r'readonly MCP_PROXY_SHA256="[0-9a-f]{64}"', text):
            errors.append(f'{path}: proxy checksum missing')
        if '"mcp-proxy==${MCP_PROXY_VERSION}"' not in text:
            errors.append(f'{path}: exact proxy download missing')
    if path.parent.name == 'wazuh':
        if not re.search(r'readonly WAZUH_INSTALL_SHA256="[0-9a-f]{64}"', text):
            errors.append(f'{path}: Wazuh installer checksum missing')
        if not re.search(r'readonly WAZUH_VERSION="4\.9\.[0-9]+"', text):
            errors.append(f'{path}: exact Wazuh 4.9 version missing')
for error in errors:
    print(error)
sys.exit(bool(errors))
