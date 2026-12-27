#!/bin/sh
# Ponto de entrada do contêiner do Tailscale do compose (0.22.0).
#
# Roda só o tailscaled (sem o "containerboot" da imagem, que desistia do login por link em 60 s).
# O login, a aprovação do Funnel e o encaminhamento do HTTPS para o Qasa são feitos pelo assistente
# do Qasa (etapa Celulares), que conversa com o tailscaled pelo arquivo de controle compartilhado.
set -eu

SOCK=/var/run/tailscale/tailscaled.sock
QUEM="${QASA_UID:-1000}"

# O tailscaled só aceita mudanças do root ou do "operador". O Qasa roda com o usuário QASA_UID,
# então criamos aqui um usuário com o mesmo número para virar o operador.
if ! grep -q "^[^:]*:[^:]*:$QUEM:" /etc/passwd; then
  adduser -D -H -u "$QUEM" qasa
fi
OPERADOR=$(grep "^[^:]*:[^:]*:$QUEM:" /etc/passwd | cut -d: -f1)

# CasaOS: a pasta de dados do Qasa é criada pelo CasaOS como root. Este contêiner roda como root,
# então põe o dono certo (o usuário do Qasa). No Docker puro esta pasta não está montada aqui.
if [ -d /qasa-dados ]; then
  # "|| echo": se o disco não aceitar chown, o Tailscale continua (o Qasa avisa no registro se não conseguir gravar).
  chown "$QUEM:${QASA_GID:-$QUEM}" /qasa-dados || echo "aviso: não consegui mudar o dono de /qasa-dados"
fi
# CasaOS: a pasta de fotos também nasce do root (e as que a pessoa cria pelo app Arquivos também). Para o envio
# e a lixeira, o Qasa precisa gravar nas PASTAS (criar arquivos, mover para .qasa-lixeira). Só as pastas que
# são do root mudam de dono; os arquivos, nunca. "-h": um link nunca leva o chown para fora das fotos.
# Sem argumento: a árvore toda. Com "rapido": só as pastas das pessoas (1º nível), para não varrer a
# biblioteca inteira a cada minuto (o disco pode dormir e o laço abaixo não fica parado esperando).
acertar_pastas_de_fotos() {
  [ -d /qasa-fotos ] || return 0
  if [ "${1:-}" = rapido ]; then FUNDO="-maxdepth 1"; else FUNDO=""; fi
  # $FUNDO sem aspas de propósito: vazio, some; senão vira as duas palavras -maxdepth 1.
  find /qasa-fotos $FUNDO -type d -user 0 -exec chown -h "$QUEM:${QASA_GID:-$QUEM}" {} + || echo "aviso: não consegui mudar o dono das pastas de fotos"
}

# Um arquivo de controle que sobrou da última vez enganaria a espera abaixo: apaga antes.
rm -f "$SOCK"
tailscaled --tun=userspace-networking --statedir=/var/lib/tailscale --socket="$SOCK" &
PID=$!
# Em segundo plano: numa biblioteca grande a varredura demora, e o Tailscale não precisa esperar por ela.
acertar_pastas_de_fotos &

# Espera o tailscaled responder e sair do estado inicial (até 30 s).
i=0
while [ "$i" -lt 30 ]; do
  ESTADO=$(tailscale --socket="$SOCK" status --json 2>/dev/null | grep -o '"BackendState": "[A-Za-z]*"' || true)
  [ -n "$ESTADO" ] && [ "$ESTADO" != '"BackendState": "NoState"' ] && break
  sleep 1; i=$((i + 1))
done

tailscale --socket="$SOCK" set --operator="$OPERADOR" --hostname="${TS_HOSTNAME:-qasa}" || true

# Jeito antigo (opcional): chave de autenticação no .env. Só é usada se ainda não houver login.
if [ -n "${TS_AUTHKEY:-}" ] && tailscale --socket="$SOCK" status --json 2>/dev/null | grep -q '"BackendState": "NeedsLogin"'; then
  tailscale --socket="$SOCK" login --auth-key="$TS_AUTHKEY" --hostname="${TS_HOSTNAME:-qasa}" --operator="$OPERADOR" --timeout=60s || true
fi

# "Sair do Tailscale" (logout) cria um perfil novo, que pode vir sem o operador. Confere a cada 10 s
# e põe o operador de volta, para o assistente conseguir pedir o próximo login.
# A cada 1 min (6 voltas) as pastas das pessoas, e a cada 5 min (30 voltas) a árvore toda, acerta também as pastas de fotos criadas depois (ex.: pelo app Arquivos do CasaOS).
VOLTAS=0
while kill -0 "$PID" 2>/dev/null; do
  sleep 10
  VOLTAS=$((VOLTAS + 1))
  if [ $((VOLTAS % 30)) -eq 0 ]; then acertar_pastas_de_fotos; elif [ $((VOLTAS % 6)) -eq 0 ]; then acertar_pastas_de_fotos rapido; fi
  if ! tailscale --socket="$SOCK" debug prefs 2>/dev/null | grep -q "\"OperatorUser\": \"$OPERADOR\""; then
    tailscale --socket="$SOCK" set --operator="$OPERADOR" --hostname="${TS_HOSTNAME:-qasa}" || true
  fi
done
wait "$PID"
