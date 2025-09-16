Script de Backup Automatizado com Zstandard e Notificações via Telegram
Este é um script Bash robusto para automatizar o backup de diretórios e bancos de dados MariaDB/MySQL. Ele utiliza compressão Zstandard de alta performance, realiza verificação de integridade, implementa políticas de retenção e envia relatórios detalhados de status (início, sucesso, erro) via Telegram.

Funcionalidades Principais
Backup de Diretórios: Compacta diretórios especificados usando tar.

Backup de Bancos de Dados: Realiza dump de bancos de dados MariaDB/MySQL que estão rodando em contêineres Docker (mysqldump).

Compressão Eficiente: Utiliza zstd para uma compressão rápida e com alta taxa de compactação.

Notificações via Telegram: Envia mensagens no início e no final de cada execução, alertas de erro e anexa o arquivo de log completo ao final do processo.

Verificação de Integridade: Garante que os arquivos de backup não estão corrompidos, com dois níveis de verificação (rápida e completa).

Política de Retenção (Limpeza): Apaga backups antigos automaticamente, seja por contagem (manter os X últimos) ou por tempo (apagar backups com mais de Y dias).

Logs Detalhados: Gera um arquivo de log completo com a saída de todos os comandos (verbose), métricas de tempo e status, além de realizar a rotação automática dos logs.

Configuração Centralizada: Todas as configurações são feitas em um arquivo .env, mantendo o script limpo e flexível.

Tratamento de Erros: O script para imediatamente em caso de erro (set -e) e envia uma notificação de falha detalhada.

Pré-requisitos
Para que o script funcione corretamente, os seguintes pacotes devem estar instalados no sistema:

bash (versão 4 ou superior)

zstd

docker

curl

Utilitários GNU Core (tar, date, du, find, mv, rm, sed, awk, tee)

Instalação e Configuração
Clone ou baixe os arquivos:
Coloque o script bk_runtime.sh em um diretório de sua escolha (ex: /opt/backup_script/).

Crie o arquivo de configuração .env:
No mesmo diretório do script, crie um arquivo chamado .env. Use o template abaixo como base e preencha com suas informações.

Ini, TOML

# .env - Arquivo de Configuração para o Script de Backup

# --- AMBIENTE ---
# Diretório base onde os backups serão armazenados.
BACKUP_BASE="/mnt/SLAVE1/BACKUPS"
# Diretório base a partir do qual os caminhos relativos serão resolvidos.
# Se os diretórios a serem backupeados estão em /home/user/app, e o script está em /opt/scripts,
# defina BASE_DIR_EXECUTION=/home/user/app
# Se deixado em branco, usará o diretório do próprio script.
BASE_DIR_EXECUTION=

# --- FUNCIONALIDADE ---
# Nível de compressão Zstandard (1-19). Níveis mais altos são mais lentos.
ZSTD_LEVEL=19

# --- VERIFICAÇÃO E LIMPEZA ---
# Ativar a verificação de integridade dos arquivos de backup. (true/false)
ENABLE_INTEGRITY_CHECK=true
# 'true' = zstdcat | tar (lento, verifica o conteúdo do tar)
# 'false' = zstd -t (rápido, verifica apenas a compressão zstd)
USE_FULL_VERIFICATION=true

# Limpeza por quantidade de cópias. Manter os últimos X backups de cada item.
# Deixe em 0 para desativar.
KEEP_BACKUP_COUNT=3
# Limpeza geral por tempo. Apagar backups com mais de X dias.
# Deixe em 0 para desativar.
KEEP_BACKUPS_DAYS=7

# --- LOGS ---
LOG_FILE="/var/log/backup_geral.log"
LOG_MAX_SIZE_KB=1024 # 1 MB
LOG_BACKUP_COUNT=5

# --- TELEGRAM ---
# Crie um bot com o @BotFather para obter o token.
TELEGRAM_BOT_TOKEN="SEU_TOKEN_AQUI"
# Use o @userinfobot para obter o ID do seu chat ou grupo (lembre-se do "-" para grupos).
TELEGRAM_CHAT_ID="SEU_CHAT_ID_AQUI"

# --- LISTA DE BACKUPS ---
# Formato: "nome_amigavel:caminho_relativo_ao_BASE_DIR_EXECUTION"
DIRECTORIES=(
    "meu_site_html:public_html"
    "configuracoes_app:config"
)

# Formato: "nome_banco:nome_amigavel_para_diretorio_destino"
DATABASES=(
    "meu_banco_principal:DB/principal"
    "banco_wordpress:DB/wordpress"
)

# --- DOCKER & DATABASE ---
DB_CONTAINER_NAME="mariadb"
DB_USER="seu_usuario_do_banco"
DB_PASSWORD="sua_senha_do_banco"
Dê permissão de execução ao script:

Bash

chmod +x bk_runtime.sh
Uso
Execução Manual
Você pode executar o script manualmente para testar suas configurações. Pode ser necessário usar sudo se o script precisar de permissões elevadas para ler diretórios ou escrever no arquivo de log (/var/log).

Bash

sudo ./bk_runtime.sh
Agendamento com Cron
A forma de uso principal é através de um agendamento cron para que os backups rodem automaticamente.

Abra o editor de crontab:

Bash

sudo crontab -e
Adicione uma linha para agendar a execução do script. O exemplo abaixo executa o backup todos os dias às 02:00 da manhã. Lembre-se de usar o caminho completo para o script.

Snippet de código

# Executa o script de backup todos os dias às 2h da manhã
0 2 * * * /caminho/completo/para/o/script/bk_runtime.sh
Exemplo de caminho completo: /opt/backup_script/bk_runtime.sh

Gerenciamento de Logs
Arquivo Principal: O log detalhado de cada execução é salvo em /var/log/backup_geral.log (ou no caminho definido em LOG_FILE).

Envio para o Telegram: Uma cópia deste arquivo de log é enviada como anexo para o Telegram ao final de cada execução bem-sucedida ou com falha.

Rotação: Para evitar que o arquivo de log cresça indefinidamente, o script o rotaciona sempre que ele atinge o tamanho definido em LOG_MAX_SIZE_KB. Os logs antigos são mantidos como backup_geral.log.1, backup_geral.log.2, etc.