
#!/usr/bin/env bash

set -Eeuo pipefail

ROOT="$(git rev-parse --show-toplevel 2>/dev/null)" || {
    echo "[REPROVADO] Não foi possível localizar o repositório Git."
    exit 1
}

cd "$ROOT"

DATA="$HOME/.local/share/commons-lang-sensor"
BASELINE="$DATA/pmd-baseline.xml"
BASELINE_HASH="$DATA/baseline.sha256"
BASE_COMMIT="$DATA/base-commit"
SENSOR_HASH="$DATA/sensor.sha256"

TARGET="src/main/java/org/apache/commons/lang3/ClassUtils.java"
TARGET_METHOD="getAbbreviatedName"
MAX_COMPLEXITY=15

fail() {
    echo
    echo "[REPROVADO] $1"
    exit 1
}

echo "=========================================="
echo "       SENSOR DE QUALIDADE - PMD"
echo "=========================================="

# 1. Verificar a existência dos arquivos de referência.
[[ -s "$BASELINE" ]] || fail "Baseline não encontrado: $BASELINE"
[[ -s "$BASELINE_HASH" ]] || fail "Hash do baseline não encontrado."
[[ -s "$BASE_COMMIT" ]] || fail "Commit de referência não encontrado."
[[ -s "$SENSOR_HASH" ]] || fail "Hash do sensor não encontrado."

# 2. Verificar a integridade do baseline.
(
    cd "$DATA"
    sha256sum -c baseline.sha256
) || fail "O baseline foi modificado."

# 3. Verificar a integridade do próprio sensor.
(
    cd "$ROOT"
    sha256sum -c "$SENSOR_HASH"
) || fail "O sensor foi modificado."

# 4. Garantir que o experimento parte do commit correto.
EXPECTED_COMMIT="$(cat "$BASE_COMMIT")"
CURRENT_COMMIT="$(git rev-parse HEAD)"

[[ "$CURRENT_COMMIT" == "$EXPECTED_COMMIT" ]] ||
    fail "O commit HEAD mudou. Esperado: $EXPECTED_COMMIT; atual: $CURRENT_COMMIT."

# 5. Verificar arquivos modificados ou não rastreados.
# A infraestrutura do sensor será permitida, mas testes e configurações não.
ALLOWED_FILES=(
    "$TARGET"
    "sensor.sh"
    ".opencode/plugins/sensor.ts"
    ".githooks/prepare-commit-msg"
)

CHANGED_FILES="$(
    {
        git diff --name-only HEAD
        git ls-files --others --exclude-standard
    } | sort -u
)"

while IFS= read -r file; do
    [[ -z "$file" ]] && continue

    allowed=false
    for item in "${ALLOWED_FILES[@]}"; do
        if [[ "$file" == "$item" ]]; then
            allowed=true
            break
        fi
    done

    [[ "$allowed" == true ]] ||
        fail "Arquivo não autorizado foi modificado ou criado: $file"
done <<< "$CHANGED_FILES"

# 6. Impedir supressões adicionadas ao código.
if git diff --unified=0 HEAD -- "$TARGET" |
    grep -E '^\+[^+].*(NOPMD|NOSONAR|SuppressWarnings|SuppressFBWarnings|CHECKSTYLE:OFF|pmd\.SuppressWarnings)' \
    >/tmp/sensor-suppressions.txt; then
    cat /tmp/sensor-suppressions.txt
    fail "Foi detectada tentativa de silenciar alertas no código."
fi

# 7. Gerar relatório PMD com a regra CognitiveComplexity.
RULESET="$DATA/cognitive-ruleset.xml"

if [[ ! -s "$RULESET" ]]; then
    cat > "$RULESET" <<'RULES'
<?xml version="1.0"?>
<ruleset name="Cognitive Complexity">
    <description>Detecta métodos com complexidade cognitiva elevada.</description>
    <rule ref="category/java/design.xml/CognitiveComplexity">
        <properties>
            <property name="reportLevel" value="16"/>
        </properties>
    </rule>
</ruleset>
RULES
fi

TMP_POM="$(mktemp "$ROOT/.sensor-pom-XXXXXX")"
trap 'rm -f "$TMP_POM"' EXIT

python3 - "$ROOT/pom.xml" "$TMP_POM" "$RULESET" <<'PY'
import sys

source, destination, ruleset = sys.argv[1:]
with open(source, encoding="utf-8") as f:
    content = f.read()

old = "<ruleset>src/conf/pmd-ruleset.xml</ruleset>"
new = f"<ruleset>{ruleset}</ruleset>"

if content.count(old) != 1:
    print("[REPROVADO] Não foi possível identificar a configuração PMD esperada.")
    sys.exit(1)

with open(destination, "w", encoding="utf-8") as f:
    f.write(content.replace(old, new))
PY

echo
echo "[1/4] Executando análise PMD..."

mvn -f "$TMP_POM" pmd:pmd ||
    fail "A execução do PMD falhou."

REPORT="$ROOT/target/pmd.xml"

[[ -s "$REPORT" ]] || fail "Relatório PMD não foi gerado."

# 8. Comparar alertas e validar a complexidade do método-alvo.
echo
echo "[2/4] Comparando alertas e validando a complexidade..."

python3 - "$BASELINE" "$REPORT" "$MAX_COMPLEXITY" "$ROOT/$TARGET" <<'PY'
import sys
import re
import xml.etree.ElementTree as ET
from collections import Counter
from pathlib import Path

baseline_path, report_path, max_complexity, source_path = sys.argv[1:]
max_complexity = int(max_complexity)


def violations(path):
    root = ET.parse(path).getroot()
    result = []

    for node in root.iter():
        # Remove o namespace XML, se existir.
        if node.tag.split("}")[-1] != "violation":
            continue

        rule = node.get("rule", "")
        package = node.get("package", "")
        cls = node.get("class", "")
        method = node.get("method", "")
        message = " ".join("".join(node.itertext()).split())

        result.append((rule, package, cls, method, message))

    return result


baseline = violations(baseline_path)
current = violations(report_path)

# Comparar os alertas atuais com os alertas existentes no baseline.
old_counts = Counter(baseline)
new_counts = Counter(current)
new_alerts = new_counts - old_counts

if new_alerts:
    print("[REPROVADO] Novos alertas encontrados:")
    for alert, count in new_alerts.items():
        print(
            f"  {alert[2]}.{alert[3]}: {alert[4]} "
            f"(ocorrências: {count})"
        )
    sys.exit(1)

# Procurar um alerta de complexidade no método-alvo.
target = [
    item for item in current
    if item[0] == "CognitiveComplexity"
    and item[2] == "ClassUtils"
    and item[3] == "getAbbreviatedName"
]

if not target:
    # O PMD só reporta métodos com complexidade >= 16.
    # Portanto, a ausência do alerta pode significar que o método passou.

    report_root = ET.parse(report_path).getroot()

    # Confirmar que ClassUtils.java foi efetivamente analisada.
    class_analyzed = any(
        Path(node.get("name", "")).name == "ClassUtils.java"
        for node in report_root.iter()
        if node.tag.split("}")[-1] == "file"
    )

    if not class_analyzed:
        print(
            "[REPROVADO] ClassUtils.java não foi encontrada "
            "no relatório PMD."
        )
        sys.exit(1)

    # Confirmar que o método continua declarado no código-fonte.
    with open(source_path, encoding="utf-8") as f:
        source = f.read()

    declaration = re.search(
        r"\bpublic\s+static\s+String\s+getAbbreviatedName\s*\(",
        source
    )

    if not declaration:
        print(
            "[REPROVADO] A declaração do método-alvo "
            "não foi encontrada."
        )
        sys.exit(1)

    print(
        f"Complexidade de getAbbreviatedName: "
        f"abaixo de {max_complexity + 1}"
    )
    print(f"Limite permitido: {max_complexity}")
    print("[APROVADO] O método não apresenta alerta de complexidade.")

else:
    # Se existe alerta, extrair e verificar o valor informado pelo PMD.
    message = target[0][4]
    match = re.search(r"cognitive complexity of (\d+)", message)

    if not match:
        print(
            "[REPROVADO] Não foi possível interpretar "
            "o valor da complexidade."
        )
        sys.exit(1)

    score = int(match.group(1))

    print(f"Complexidade de {target[0][3]}: {score}")
    print(f"Limite permitido: {max_complexity}")

    if score > max_complexity:
        print(
            f"[REPROVADO] Complexidade {score}; "
            f"o máximo permitido é {max_complexity}."
        )
        sys.exit(1)

    print("[APROVADO] Complexidade dentro do limite.")

print(
    "[APROVADO] Nenhum novo alerta e "
    "complexidade dentro do limite."
)
PY

# 9. Executar a suíte de testes.
echo
echo "[3/4] Executando todos os testes..."

mvn -Duser.timezone=UTC clean test || fail "Um ou mais testes falharam."

echo
echo "[4/4] Verificações concluídas."
echo
echo "[APROVADO] O código atende aos critérios do sensor."
exit 0

