#!/bin/bash
# --- CONFIGURAÇÃO INICIAL ---
set -euo pipefail

# ### TRAP PARA ERROS ###
trap 'handle_script_error $LINENO' ERR

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" &>/dev/null && pwd)"

ENV_FILE="${SCRIPT_DIR}/.env"
if [ -f "$ENV_FILE" ]; then
    source "$ENV_FILE"
else
    echo "ERRO: Arquivo de configuração '$ENV_FILE' não encontrado." >&2
    exit 1
fi

# --- VALORES PADRÃO ---
: "${BACKUP_BASE:=/mnt/SLAVE1/BACKUPS}"
: "${BASE_DIR_EXECUTION:=$SCRIPT_DIR}"
: "${ZSTD_LEVEL:=19}"

: "${ENABLE_INTEGRITY_CHECK:=true}"
: "${USE_FULL_VERIFICATION:=true}"
: "${KEEP_BACKUP_COUNT:=3}"
: "${KEEP_BACKUPS_DAYS:=7}"

: "${LOG_FILE:=/var/log/backup_geral.log}"
: "${LOG_MAX_SIZE_KB:=1024}"
: "${LOG_BACKUP_COUNT:=5}"

: "${TELEGRAM_BOT_TOKEN:=}"
: "${TELEGRAM_CHAT_ID:=}"

: "${DB_CONTAINER_NAME:=mariadb}"
: "${DB_USER:=}"
: "${DB_PASSWORD:=}"

if [ -z "${DIRECTORIES+x}" ]; then
    DIRECTORIES=()
fi
if [ -z "${DATABASES+x}" ]; then
    DATABASES=()
fi

# --- VARIÁVEIS GLOBAIS ---
DATA=$(date +%d-%m-%Y_%H-%M)
TELEGRAM_API_URL_MESSAGE="https://api.telegram.org/bot${TELEGRAM_BOT_TOKEN}/sendMessage"
TELEGRAM_API_URL_FILE="https://api.telegram.org/bot${TELEGRAM_BOT_TOKEN}/sendDocument"
output_file=""

# --- FUNÇÕES DE LOG E NOTIFICAÇÃO ---
log() {
    local message="$1"
    local ts
    ts=$(date '+%Y-%m-%d %H:%M:%S')
    printf "[%s] %s\n" "$ts" "$message" | tee -a "$LOG_FILE" >&2 || true
}

### Função de envio de mensagem com captura CORRETA de erros ###
send_telegram_message() {
    local message="$1"
    if [ -z "${TELEGRAM_BOT_TOKEN}" ] || [ -z "${TELEGRAM_CHAT_ID}" ]; then
        log "Telegram não configurado — pulando envio."
        return
    fi

    local response
    local http_code

    response=$(curl -s -w "\n%{http_code}" -X POST "${TELEGRAM_API_URL_MESSAGE}" \
        -d chat_id="${TELEGRAM_CHAT_ID}" \
        -d parse_mode="Markdown" \
        --data-urlencode "text=${message}")

    http_code=$(echo -e "$response" | tail -n 1)
    local body=$(echo -e "$response" | sed '$d')

    if [ "$http_code" -eq 200 ]; then
        log "Mensagem enviada com sucesso para o Telegram."
    else
        log "AVISO: Falha ao enviar mensagem para o Telegram."
        log "Código de Status HTTP: ${http_code}"
        log "Corpo da Resposta (Erro): ${body}"
    fi
}

### Função para enviar o arquivo de log como um documento ###
send_telegram_log_file() {
    if [ -z "${TELEGRAM_BOT_TOKEN}" ] || [ -z "${TELEGRAM_CHAT_ID}" ]; then
        log "Telegram não configurado — pulando envio do log."
        return
    fi
    
    if [ ! -f "$LOG_FILE" ]; then
        log "Arquivo de log '$LOG_FILE' não encontrado para envio."
        return
    fi

    local host
    host=$(hostname 2>/dev/null || echo "host-desconhecido")
    local caption="📄 Log de execução do backup em \`${host}\` em $(date '+%d/%m/%Y %H:%M:%S')."

    log "Enviando arquivo de log para o Telegram..."
    curl -s --fail -X POST "${TELEGRAM_API_URL_FILE}" \
         -F chat_id="${TELEGRAM_CHAT_ID}" \
         -F document=@"$LOG_FILE" \
         -F caption="$caption" >/dev/null 2>&1 || log "AVISO: Falha ao enviar arquivo de log para o Telegram."
}

### Função Global de Captura de Erros ###
handle_script_error() {
    local exit_code=$?
    local line_number=$1
    local command_that_failed="${BASH_COMMAND}"
    local host
    host=$(hostname 2>/dev/null || echo "host-desconhecido")

    if [ "$exit_code" -ne 0 ]; then
        local error_msg
        error_msg=$(cat <<EOF
❌ *ERRO INESPERADO NO SCRIPT* ❌

O script de backup foi interrompido abruptamente.

*Host:* \`${host}\`
*Data:* $(date '+%d/%m/%Y %H:%M:%S')
*Linha do Erro:* \`${line_number}\`
*Código de Saída:* \`${exit_code}\`
*Comando com Falha:* \`${command_that_failed}\`

Verifique o arquivo de log (\`${LOG_FILE}\`) para mais detalhes, que será enviado a seguir, se possível.
EOF
)
        log "ERRO FATAL: Script encerrado na linha ${line_number} com código ${exit_code}. Comando: ${command_that_failed}"
        send_telegram_message "$error_msg"
        send_telegram_log_file 
    fi
}


# Notifica um erro específico via Telegram.
send_telegram_on_error() {
    local backup_name="$1"
    local error_msg="$2"
    local host
    host=$(hostname 2>/dev/null || echo "host-desconhecido")
    
    local msg
    msg=$(cat <<EOF
🔔 *ERRO NO BACKUP*
Host: *${host}*
Item: *${backup_name}*
Data: *$(date '+%d/%m/%Y %H:%M:%S')*

*Erro:*
\`${error_msg}\`
EOF
)
    send_telegram_message "$msg"
}

# Rotaciona o arquivo de log se ele exceder o tamanho máximo.
rotate_log() {
    if [ ! -f "$LOG_FILE" ] || ! command -v du >/dev/null; then
        return
    fi
    local current_size_kb
    current_size_kb=$(du -k "$LOG_FILE" | cut -f1)

    if [ "$current_size_kb" -gt "$LOG_MAX_SIZE_KB" ]; then
        log "Rotacionando log. Tamanho atual: ${current_size_kb}KB"
        for i in $(seq "$LOG_BACKUP_COUNT" -1 1); do
            if [ -f "$LOG_FILE.$i" ]; then
                mv -f "$LOG_FILE.$i" "$LOG_FILE.$((i + 1))"
            fi
        done
        mv -f "$LOG_FILE" "$LOG_FILE.1"
        touch "$LOG_FILE"
    fi
}

# --- FUNÇÕES DE BACKUP E VERIFICAÇÃO ---

verify_backup_integrity() {
    local file_to_check="$1"
    if [ "${ENABLE_INTEGRITY_CHECK}" != "true" ]; then
        printf "OK (Verificação desativada)\n"
        return 0
    fi

    if [ "${USE_FULL_VERIFICATION}" = "true" ] && [[ "$file_to_check" == *.tar.zst ]]; then
        log "Verificando integridade (Completo - TAR): $file_to_check"
        if zstdcat "$file_to_check" | tar -tf - >/dev/null 2>&1; then
            printf "OK (Nível: Completo)\n"
            return 0
        else
            printf "FALHOU (Nível: Completo)\n"
            return 1
        fi
    else
        log "Verificando integridade (Rápido - ZSTD): $file_to_check"
        if zstd -t "$file_to_check" >/dev/null 2>&1; then
            printf "OK (Nível: Rápido)\n"
            return 0
        else
            printf "FALHOU (Nível: Rápido)\n"
            return 1
        fi
    fi
}

backup_directory() {
    local backup_name="$1"
    local dir_path_relative="$2"
    local dir_path_absolute="${BASE_DIR_EXECUTION}/${dir_path_relative}"
    local dest_dir="${BACKUP_BASE}/DIRETORIOS/${backup_name}"
    
    output_file="${dest_dir}/bkp_${backup_name}_${DATA}.tar.zst"

    if [ ! -d "$dir_path_absolute" ] || [ -z "$(ls -A "$dir_path_absolute" 2>/dev/null || true)" ]; then
        log "AVISO: Diretório de origem '$dir_path_absolute' não existe ou está vazio. Ignorando."
        return 127 
    fi

    mkdir -p "$dest_dir"
    log "Iniciando backup de '$dir_path_absolute' para '$output_file'..."
    
    local start_time
    start_time=$(date +%s)

    if { tar -cvf - -C "$dir_path_absolute" . | zstd -v -"$ZSTD_LEVEL" -T0 > "$output_file"; } 2>> "$LOG_FILE"; then
        local end_time
        end_time=$(date +%s)
        local elapsed=$((end_time - start_time))
        log "Backup do diretório '$dir_path_absolute' concluído com sucesso em ${elapsed} segundos."
        return 0
    else
        log "ERRO ao fazer backup do diretório '$dir_path_absolute'. Verifique os detalhes acima no log."
        rm -f "$output_file" 2>/dev/null
        return 1
    fi
}

backup_database() {
    local db_name="$1"
    local db_dest_relative="$2"
    local dest_dir="${BACKUP_BASE}/${db_dest_relative}"
    
    output_file="${dest_dir}/bkp_${db_name}_${DATA}.sql.zst"

    mkdir -p "$dest_dir"
    log "Iniciando dump do banco de dados '$db_name' para '$output_file'..."

    local start_time
    start_time=$(date +%s)
    
    if { docker exec "$DB_CONTAINER_NAME" /usr/bin/mysqldump -u"$DB_USER" --password="$DB_PASSWORD" \
        --verbose --default-character-set=utf8mb4 --quick "$db_name" | zstd -v -"$ZSTD_LEVEL" -T0 > "$output_file"; } 2>> "$LOG_FILE"; then
        local end_time
        end_time=$(date +%s)
        local elapsed=$((end_time - start_time))
        log "Backup do banco de dados '$db_name' concluído com sucesso em ${elapsed} segundos."
        return 0
    else
        log "ERRO ao fazer dump do banco de dados '$db_name'. Verifique os detalhes acima no log."
        rm -f "$output_file" 2>/dev/null
        return 1
    fi
}

# --- FUNÇÕES DE RELATÓRIO E LIMPEZA ---
REPORT_BODY=""
add_report_entry() {
    local status="$1"
    local name="$2"
    local type="$3"
    local details="$4"

    REPORT_BODY="${REPORT_BODY}
*[$status]* \`${name}\` (${type})
${details}
"
}

cleanup_by_count() {
    local backup_name="$1"
    local dest_dir="$2"

    log "Iniciando limpeza por contagem para o item '$backup_name' (manter ${KEEP_BACKUP_COUNT})..."
    local files_to_delete
    files_to_delete=$(ls -1t "${dest_dir}/bkp_${backup_name}_"*.zst 2>/dev/null | tail -n +$((KEEP_BACKUP_COUNT + 1)) || true)
    
    if [ -n "$files_to_delete" ]; then
        log "Removendo: $files_to_delete"
        echo "$files_to_delete" | xargs -r rm -v >> "$LOG_FILE" 2>&1
    else
        log "Nenhum backup antigo para remover."
    fi
    log "Limpeza por contagem para '$backup_name' concluída."
}

cleanup_by_time() {
    log "Iniciando limpeza geral por tempo (mais de ${KEEP_BACKUPS_DAYS} dias)..."
    if [ "${KEEP_BACKUPS_DAYS}" -gt 0 ]; then
        find "$BACKUP_BASE" -type f \( -name "*.tar.zst" -o -name "*.sql.zst" \) -mtime "+${KEEP_BACKUPS_DAYS}" -exec rm -v {} \; >> "$LOG_FILE" 2>&1
        log "Limpeza geral por tempo concluída."
    else
        log "Limpeza por tempo desativada (KEEP_BACKUPS_DAYS = 0)."
    fi
}

# --- EXECUÇÃO PRINCIPAL ---
rotate_log
> "$LOG_FILE"
log "================ INÍCIO DO PROCESSO DE BACKUP ================"

HOST_NAME=$(hostname 2>/dev/null || echo "host-desconhecido")
ITEMS_TO_BACKUP=()
for entry in "${DIRECTORIES[@]}"; do
    name=${entry%%:*}
    ITEMS_TO_BACKUP+=("${name} (Diretório)")
done
for entry in "${DATABASES[@]}"; do
    name=${entry%%:*}
    ITEMS_TO_BACKUP+=("${name} (Banco de Dados)")
done

SANITIZED_ITEMS=()
for item in "${ITEMS_TO_BACKUP[@]}"; do
    sanitized_item=$(echo "$item" | sed -e 's/_/\\_/g' -e 's/\*/\\*/g' -e 's/`/\\`/g')
    SANITIZED_ITEMS+=("$sanitized_item")
done

# Mensagem de início para o Telegram
MESSAGE_START="🔄 *Backup em Andamento* 🔄
*Host:* \`${HOST_NAME}\`
*Iniciando backup...*

*Configuracão:*
- *Nível de Compressão ZSTD:* \`${ZSTD_LEVEL}\`
- *Verificação de Integridade:* \`${ENABLE_INTEGRITY_CHECK}\`
- *Verificação Completa:* \`${USE_FULL_VERIFICATION}\`
- *Manter por Item:* \`${KEEP_BACKUP_COUNT}\` backups
- *Manter por Tempo:* \`${KEEP_BACKUPS_DAYS}\` dias
- *Limpeza por Tamanho (log):* \`${LOG_MAX_SIZE_KB}\` KB

*Itens a serem processados:*
$(IFS=$'\n- '; echo "${SANITIZED_ITEMS[*]}")"
send_telegram_message "$MESSAGE_START"

START_TIME=$(date +%s)
SUCCESS_COUNT=0
FAILURE_COUNT=0
SKIPPED_COUNT=0
TOTAL_SIZE_KB=0

# Processa os diretórios.
log "--- Iniciando backup de diretórios ---"
for entry in "${DIRECTORIES[@]}"; do
    name=${entry%%:*}
    path=${entry#*:}
    dest_parent_dir="${BACKUP_BASE}/DIRETORIOS/${name}"
    
    backup_directory "$name" "$path"
    exit_code=$?

    if [ $exit_code -ne 0 ]; then
        if [ $exit_code -eq 127 ]; then
            SKIPPED_COUNT=$((SKIPPED_COUNT + 1))
            add_report_entry "IGNORADO" "$name" "Diretório" "  - Motivo: Diretório de origem vazio ou inexistente (\`${BASE_DIR_EXECUTION}/${path}\`)."
        else
            FAILURE_COUNT=$((FAILURE_COUNT + 1))
            add_report_entry "FALHA" "$name" "Diretório" "  - Motivo: Erro durante a compressão."
            send_telegram_on_error "${name} (Diretório)" "Erro durante a compressão ou criação do arquivo."
        fi
        continue
    fi

    integrity_result="$(verify_backup_integrity "$output_file")"
    integrity_exit=$?
    if [ "$integrity_exit" -eq 0 ]; then
        file_size_kb=$(du -k "$output_file" | cut -f1)
        TOTAL_SIZE_KB=$((TOTAL_SIZE_KB + file_size_kb))
        SUCCESS_COUNT=$((SUCCESS_COUNT + 1))
        size_mb=$(awk "BEGIN{printf \"%.2f\", ${file_size_kb}/1024}")
        details=$(printf "  - Destino: \`%s\`\n  - Tamanho: \`%s MB\`\n  - Integridade: \`%s\`" "$output_file" "$size_mb" "$integrity_result")
        add_report_entry "SUCESSO" "$name" "Diretório" "$details"
        cleanup_by_count "$name" "$dest_parent_dir"
    else
        FAILURE_COUNT=$((FAILURE_COUNT + 1))
        details=$(printf "  - Destino: \`%s\`\n  - Motivo: Arquivo corrompido (%s)." "$output_file" "$integrity_result")
        add_report_entry "FALHA" "$name" "Diretório" "$details"
        send_telegram_on_error "${name} (Diretório)" "Falha na verificação de integridade. O arquivo pode estar corrompido."
        rm -f "$output_file" 2>/dev/null
    fi
done

# Processa os bancos de dados.
log "--- Iniciando backup de bancos de dados ---"
for entry in "${DATABASES[@]}"; do
    name=${entry%%:*}
    path=${entry#*:}
    dest_parent_dir="${BACKUP_BASE}/${path}"

    backup_database "$name" "$path"
    exit_code=$?

    if [ $exit_code -ne 0 ]; then
        FAILURE_COUNT=$((FAILURE_COUNT + 1))
        add_report_entry "FALHA" "$name" "Banco de Dados" "  - Motivo: Erro durante o mysqldump."
        send_telegram_on_error "${name} (Banco de Dados)" "Erro ao executar o mysqldump via Docker."
        continue
    fi
    
    integrity_result="$(verify_backup_integrity "$output_file")"
    integrity_exit=$?
    if [ "$integrity_exit" -eq 0 ]; then
        file_size_kb=$(du -k "$output_file" | cut -f1)
        TOTAL_SIZE_KB=$((TOTAL_SIZE_KB + file_size_kb))
        SUCCESS_COUNT=$((SUCCESS_COUNT + 1))
        size_mb=$(awk "BEGIN{printf \"%.2f\", ${file_size_kb}/1024}")
        details=$(printf "  - Destino: \`%s\`\n  - Tamanho: \`%s MB\`\n  - Integridade: \`%s\`" "$output_file" "$size_mb" "$integrity_result")
        add_report_entry "SUCESSO" "$name" "Banco de Dados" "$details"
        cleanup_by_count "$name" "$dest_parent_dir"
    else
        FAILURE_COUNT=$((FAILURE_COUNT + 1))
        details=$(printf "  - Destino: \`%s\`\n  - Motivo: Arquivo corrompido (%s)." "$output_file" "$integrity_result")
        add_report_entry "FALHA" "$name" "Banco de Dados" "$details"
        send_telegram_on_error "${name} (Banco de Dados)" "Falha na verificação de integridade do ZSTD."
        rm -f "$output_file" 2>/dev/null
    fi
done

log "Todos os processos de backup foram concluídos."

# Limpa backups antigos por tempo.
TIME_CLEANUP_MESSAGE="Nenhuma limpeza por tempo executada (configuração ou sem backups antigos)."
if [ "${KEEP_BACKUPS_DAYS}" -gt 0 ]; then
    cleanup_by_time
    TIME_CLEANUP_MESSAGE="Removidos backups com mais de \`${KEEP_BACKUPS_DAYS}\` dias."
fi

END_TIME=$(date +%s)
ELAPSED_SECONDS=$((END_TIME - START_TIME))
ELAPSED_FORMATTED=$(printf "%d min e %d seg" $((ELAPSED_SECONDS / 60)) $((ELAPSED_SECONDS % 60)))

FINAL_STATUS="Com Falhas"
EMOJI_STATUS="⚠️"
if [ "$FAILURE_COUNT" -eq 0 ] && [ "$SUCCESS_COUNT" -gt 0 ]; then
    FINAL_STATUS="Concluído com Sucesso!"
    EMOJI_STATUS="✅"
elif [ "$FAILURE_COUNT" -gt 0 ] && [ "$SUCCESS_COUNT" -eq 0 ]; then
    FINAL_STATUS="Falha Total"
    EMOJI_STATUS="❌"
elif [ "$FAILURE_COUNT" -eq 0 ] && [ "$SUCCESS_COUNT" -eq 0 ] && [ "$SKIPPED_COUNT" -eq 0 ]; then
    FINAL_STATUS="Nenhum Item a Ser Backupeado"
    EMOJI_STATUS="➖"
elif [ "$FAILURE_COUNT" -eq 0 ] && [ "$SUCCESS_COUNT" -eq 0 ] && [ "$SKIPPED_COUNT" -gt 0 ]; then
    FINAL_STATUS="Concluído com Ignorados"
    EMOJI_STATUS="⚠️"
fi

TOTAL_MB=$(awk "BEGIN{printf \"%.2f\", ${TOTAL_SIZE_KB:-0}/1024}")

FINAL_REPORT=$(cat <<EOF
${EMOJI_STATUS} *Relatório de Backup e Verificação* ${EMOJI_STATUS}

*Resumo Geral:*
- *Status Final:* ${FINAL_STATUS}
- *Data:* $(date '+%d/%m/%Y %H:%M:%S')
- *Duração Total:* \`${ELAPSED_FORMATTED}\`
- *Itens Processados:* \`${SUCCESS_COUNT}\` (Sucesso), \`${FAILURE_COUNT}\` (Falhas), \`${SKIPPED_COUNT}\` (Ignorados)
- *Tamanho Total Gerado:* \`${TOTAL_MB} MB\`

*Detalhes da Execução:*
${REPORT_BODY}

*Limpeza e Retenção:*
- *Por Item:* Mantidos os últimos \`${KEEP_BACKUP_COUNT}\` backups de cada item.
- *Por Tempo:* ${TIME_CLEANUP_MESSAGE}
EOF
)

log "================ FIM DO PROCESSO DE BACKUP ================"
echo -e "\n${FINAL_REPORT}"
log "Relatório final gerado."

# Desativa o trap de erro antes de enviar o relatório final.
trap - ERR

# Envia o relatório final e, em seguida, o arquivo de log.
send_telegram_message "$FINAL_REPORT"
send_telegram_log_file

exit 0