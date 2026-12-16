-- =====================================================================
--  WhatsApp iOS — ChatStorage.sqlite — kit de queries forenses
--  Alvo: DB Browser for SQLite (>= 3.12) ou sqlite3 CLI (>= 3.25, window functions)
--
--  REGRA ZERO: trabalhe SEMPRE numa cópia. Abrir o original com o -wal ao lado
--  faz checkpoint e DESTRÓI as versões antigas de páginas que estão no WAL
--  (a melhor fonte de mensagens apagadas). Rode wa_carve.py ANTES destas queries.
--
--  Correções de esquema (iOS):
--   * Não existem ZWACHAT / ZWAMESSAGECHAT. O chat é ZWACHATSESSION e o vínculo
--     é a FK ZWAMESSAGE.ZCHATSESSION -> ZWACHATSESSION.Z_PK.
--   * Datas NÃO são Unix epoch: são Cocoa/Core Data (segundos desde 2001-01-01 UTC).
--     Conversão: datetime(col + 978307200, 'unixepoch', 'localtime')
--   * Colunas marcadas [V] variam entre versões do app: confirme na seção 0.
-- =====================================================================


-- =====================================================================
-- 0. MAPEAMENTO DE ESQUEMA / PRÉ-VOO
-- =====================================================================

-- 0.1 Parâmetros físicos (relevantes para carving)
SELECT 'page_size'     AS k, page_size     AS v FROM pragma_page_size
UNION ALL SELECT 'page_count',     page_count     FROM pragma_page_count
UNION ALL SELECT 'freelist_count', freelist_count FROM pragma_freelist_count   -- > 0 = páginas livres com dados antigos
UNION ALL SELECT 'auto_vacuum',    auto_vacuum    FROM pragma_auto_vacuum      -- 1/2 = freelist é truncada (menos recuperação)
UNION ALL SELECT 'journal_mode',   journal_mode   FROM pragma_journal_mode;    -- 'wal' = exija o arquivo -wal

-- 0.2 Todas as tabelas/índices com root page
SELECT type, name, tbl_name, rootpage FROM sqlite_master ORDER BY type, name;

-- 0.3 Dicionário completo de colunas das tabelas Core Data (Z*)
SELECT m.name AS tabela, p.cid, p.name AS coluna, p.type AS tipo, p.pk
FROM sqlite_master m, pragma_table_info(m.name) p
WHERE m.type = 'table' AND m.name LIKE 'Z%'
ORDER BY m.name, p.cid;

-- 0.4 Contadores de entidade Core Data: Z_MAX > MAX(Z_PK) => registros do fim da tabela foram apagados
SELECT pk.Z_ENT, pk.Z_NAME, pk.Z_MAX,
       CASE pk.Z_NAME
         WHEN 'WAMessage'     THEN (SELECT MAX(Z_PK) FROM ZWAMESSAGE)
         WHEN 'WAChatSession' THEN (SELECT MAX(Z_PK) FROM ZWACHATSESSION)
         WHEN 'WAMediaItem'   THEN (SELECT MAX(Z_PK) FROM ZWAMEDIAITEM)
         WHEN 'WAGroupMember' THEN (SELECT MAX(Z_PK) FROM ZWAGROUPMEMBER)
       END AS max_pk_atual
FROM Z_PRIMARYKEY pk ORDER BY pk.Z_ENT;

-- 0.5 Volumetria
SELECT 'mensagens', COUNT(*) FROM ZWAMESSAGE
UNION ALL SELECT 'chats',   COUNT(*) FROM ZWACHATSESSION
UNION ALL SELECT 'midias',  COUNT(*) FROM ZWAMEDIAITEM
UNION ALL SELECT 'membros_grupo', COUNT(*) FROM ZWAGROUPMEMBER;

-- 0.6 Calibração de ZMESSAGETYPE (o mapeamento muda entre versões; valide com amostras)
--     Referência usual: 0 texto | 1 imagem | 2 vídeo | 3 áudio/PTT | 4 vCard | 5 localização
--     6 evento de grupo/sistema | 7 link | 8 documento | 11 GIF | 14 apagada p/ todos (revoke)
--     15 figurinha | 46 enquete | demais: sistema/chamada/view-once -> confirme pelas amostras
SELECT ZMESSAGETYPE, COUNT(*) AS qtd,
       SUM(ZTEXT IS NULL) AS sem_texto,
       SUM(ZMEDIAITEM IS NOT NULL) AS com_midia,
       MIN(datetime(ZMESSAGEDATE + 978307200,'unixepoch','localtime')) AS primeira,
       MAX(datetime(ZMESSAGEDATE + 978307200,'unixepoch','localtime')) AS ultima,
       (SELECT substr(m2.ZTEXT,1,60) FROM ZWAMESSAGE m2
         WHERE m2.ZMESSAGETYPE = m.ZMESSAGETYPE AND m2.ZTEXT IS NOT NULL LIMIT 1) AS amostra
FROM ZWAMESSAGE m GROUP BY ZMESSAGETYPE ORDER BY qtd DESC;


-- =====================================================================
-- 1. RECONSTRUÇÃO DE THREADS
-- =====================================================================

-- 1.1 Linha do tempo completa (todas as conversas), autor resolvido
--     ZSESSIONTYPE: 0 individual | 1 grupo | 2 lista de transmissão | 3 status
SELECT
  m.Z_PK                                                             AS msg_id,
  c.Z_PK                                                             AS chat_id,
  CASE c.ZSESSIONTYPE WHEN 0 THEN 'individual' WHEN 1 THEN 'grupo'
       WHEN 2 THEN 'transmissao' WHEN 3 THEN 'status' ELSE c.ZSESSIONTYPE END AS tipo_chat,
  c.ZPARTNERNAME                                                     AS chat_nome,
  c.ZCONTACTJID                                                      AS chat_jid,
  datetime(m.ZMESSAGEDATE + 978307200, 'unixepoch', 'localtime')     AS data_msg,
  datetime(m.ZSENTDATE    + 978307200, 'unixepoch', 'localtime')     AS data_envio,   -- [V]
  CASE m.ZISFROMME WHEN 1 THEN 'EU' ELSE
       COALESCE(gm.ZCONTACTNAME, pn.ZPUSHNAME, gm.ZMEMBERJID, m.ZFROMJID) END AS autor,
  COALESCE(gm.ZMEMBERJID, CASE m.ZISFROMME WHEN 1 THEN NULL ELSE m.ZFROMJID END) AS autor_jid,
  m.ZMESSAGETYPE                                                     AS tipo,
  m.ZMESSAGESTATUS                                                   AS status,
  m.ZTEXT                                                            AS texto,
  mi.ZTITLE                                                          AS legenda_midia,
  mi.ZMEDIALOCALPATH                                                 AS midia_path,
  m.ZSTANZAID                                                        AS stanza_id,    -- ID global da mensagem no protocolo
  m.ZSTARRED                                                         AS favorita      -- [V]
FROM ZWAMESSAGE m
JOIN ZWACHATSESSION c        ON c.Z_PK  = m.ZCHATSESSION
LEFT JOIN ZWAGROUPMEMBER gm  ON gm.Z_PK = m.ZGROUPMEMBER
LEFT JOIN ZWAPROFILEPUSHNAME pn ON pn.ZJID = COALESCE(gm.ZMEMBERJID, m.ZFROMJID)
LEFT JOIN ZWAMEDIAITEM mi    ON mi.Z_PK = m.ZMEDIAITEM
ORDER BY c.Z_PK, m.ZMESSAGEDATE, m.Z_PK;

-- 1.2 Uma conversa específica (troque o filtro: JID ou nome)
SELECT datetime(m.ZMESSAGEDATE + 978307200,'unixepoch','localtime') AS data,
       CASE m.ZISFROMME WHEN 1 THEN 'EU' ELSE COALESCE(gm.ZCONTACTNAME, m.ZFROMJID) END AS autor,
       m.ZTEXT, mi.ZMEDIALOCALPATH
FROM ZWAMESSAGE m
JOIN ZWACHATSESSION c       ON c.Z_PK = m.ZCHATSESSION
LEFT JOIN ZWAGROUPMEMBER gm ON gm.Z_PK = m.ZGROUPMEMBER
LEFT JOIN ZWAMEDIAITEM mi   ON mi.Z_PK = m.ZMEDIAITEM
WHERE c.ZCONTACTJID = '5521999999999@s.whatsapp.net'        -- ou: c.ZPARTNERNAME LIKE '%Nome%'
ORDER BY m.ZMESSAGEDATE, m.Z_PK;

-- 1.3 Inventário de chats (inclui removidos/arquivados)
SELECT c.Z_PK, c.ZPARTNERNAME, c.ZCONTACTJID, c.ZSESSIONTYPE,
       c.ZARCHIVED, c.ZREMOVED,                                  -- [V] ZREMOVED=1: chat apagado na UI
       c.ZMESSAGECOUNTER AS contador_app,                        -- [V]
       COUNT(m.Z_PK)     AS msgs_presentes,
       c.ZMESSAGECOUNTER - COUNT(m.Z_PK) AS diferenca_suspeita,  -- > 0 => mensagens removidas
       datetime(MIN(m.ZMESSAGEDATE)+978307200,'unixepoch','localtime') AS primeira,
       datetime(MAX(m.ZMESSAGEDATE)+978307200,'unixepoch','localtime') AS ultima,
       datetime(c.ZLASTMESSAGEDATE+978307200,'unixepoch','localtime')  AS ultima_segundo_chat
FROM ZWACHATSESSION c LEFT JOIN ZWAMESSAGE m ON m.ZCHATSESSION = c.Z_PK
GROUP BY c.Z_PK ORDER BY MAX(m.ZMESSAGEDATE) DESC;

-- 1.4 Grupos: metadados + membros
SELECT c.ZPARTNERNAME AS grupo, c.ZCONTACTJID AS grupo_jid,
       gi.ZCREATORJID, datetime(gi.ZCREATIONDATE+978307200,'unixepoch','localtime') AS criado_em,   -- [V]
       gm.ZMEMBERJID, gm.ZCONTACTNAME, gm.ZFIRSTNAME, gm.ZISADMIN, gm.ZISACTIVE                      -- [V]
FROM ZWACHATSESSION c
LEFT JOIN ZWAGROUPINFO gi   ON gi.ZCHATSESSION = c.Z_PK
LEFT JOIN ZWAGROUPMEMBER gm ON gm.ZCHATSESSION = c.Z_PK
WHERE c.ZSESSIONTYPE = 1 ORDER BY c.ZPARTNERNAME, gm.ZISADMIN DESC;

-- 1.5 Previews de links (texto/título da página guardados separadamente)
SELECT m.Z_PK, datetime(m.ZMESSAGEDATE+978307200,'unixepoch','localtime') AS data,
       d.ZTITLE, d.ZSUMMARY, d.ZMATCHEDTEXT                    -- [V]
FROM ZWAMESSAGEDATAITEM d JOIN ZWAMESSAGE m ON m.Z_PK = d.ZMESSAGE;


-- =====================================================================
-- 2. VÍNCULO DE MÍDIAS -> ARQUIVOS DO BACKUP
-- =====================================================================

-- 2.1 Mídia por mensagem (dentro do ChatStorage)
SELECT m.Z_PK AS msg_id, c.ZPARTNERNAME AS chat,
       datetime(m.ZMESSAGEDATE+978307200,'unixepoch','localtime') AS data,
       CASE m.ZISFROMME WHEN 1 THEN 'EU' ELSE m.ZFROMJID END AS autor,
       m.ZMESSAGETYPE, COALESCE(m.ZTEXT, mi.ZTITLE) AS texto_ou_legenda,
       mi.ZMEDIALOCALPATH, mi.ZTHUMBNAILLOCALPATH, mi.ZXMPPTHUMBPATH,   -- [V]
       mi.ZFILESIZE, mi.ZMOVIEDURATION, mi.ZMEDIAURL,                   -- ZMEDIAURL: CDN (mmg.whatsapp.net), arquivo cifrado
       mi.ZLATITUDE, mi.ZLONGITUDE, mi.ZVCARDNAME, mi.ZVCARDSTRING,
       hex(mi.ZMEDIAKEY) AS media_key_hex                               -- [V] chave para decifrar o .enc da CDN
FROM ZWAMESSAGE m
JOIN ZWAMEDIAITEM mi   ON mi.Z_PK = m.ZMEDIAITEM
JOIN ZWACHATSESSION c  ON c.Z_PK  = m.ZCHATSESSION
ORDER BY m.ZMESSAGEDATE;

-- 2.2 Órfãs: item de mídia sem mensagem viva (mensagem apagada, mídia ficou)
SELECT mi.Z_PK, mi.ZMESSAGE, mi.ZMEDIALOCALPATH, mi.ZTITLE, mi.ZFILESIZE
FROM ZWAMEDIAITEM mi
LEFT JOIN ZWAMESSAGE m ON m.Z_PK = mi.ZMESSAGE
WHERE m.Z_PK IS NULL;

-- 2.3 Resolução física no backup iTunes/Finder (NÃO criptografado ou já decifrado)
--     Nome em disco = <backup>/<fileID[0:2]>/<fileID>
--     Execute no sqlite3 a partir do ChatStorage copiado:
ATTACH DATABASE '/caminho/do/backup/Manifest.db' AS mf;

SELECT m.Z_PK AS msg_id,
       datetime(m.ZMESSAGEDATE+978307200,'unixepoch','localtime') AS data,
       c.ZPARTNERNAME AS chat,
       COALESCE(m.ZTEXT, mi.ZTITLE) AS texto_ou_legenda,
       mi.ZMEDIALOCALPATH,
       f.fileID,
       substr(f.fileID,1,2) || '/' || f.fileID AS arquivo_no_backup,
       CASE WHEN f.fileID IS NULL THEN 'AUSENTE NO BACKUP' ELSE 'OK' END AS situacao
FROM ZWAMESSAGE m
JOIN ZWAMEDIAITEM mi  ON mi.Z_PK = m.ZMEDIAITEM
JOIN ZWACHATSESSION c ON c.Z_PK  = m.ZCHATSESSION
LEFT JOIN mf.Files f
       ON f.domain = 'AppDomainGroup-group.net.whatsapp.WhatsApp.shared'
      AND f.relativePath IN (mi.ZMEDIALOCALPATH,
                             'Message/' || mi.ZMEDIALOCALPATH,
                             ltrim(mi.ZMEDIALOCALPATH, '/'))
WHERE mi.ZMEDIALOCALPATH IS NOT NULL
ORDER BY m.ZMESSAGEDATE;

-- 2.4 Arquivos de mídia no backup SEM referência no banco (mensagem apagada, arquivo sobreviveu)
SELECT f.fileID, f.relativePath
FROM mf.Files f
WHERE f.domain = 'AppDomainGroup-group.net.whatsapp.WhatsApp.shared'
  AND f.relativePath LIKE 'Message/Media/%' AND f.flags = 1
  AND NOT EXISTS (SELECT 1 FROM ZWAMEDIAITEM mi
                  WHERE f.relativePath IN (mi.ZMEDIALOCALPATH, 'Message/' || mi.ZMEDIALOCALPATH)
                     OR f.relativePath IN (mi.ZTHUMBNAILLOCALPATH, 'Message/' || mi.ZTHUMBNAILLOCALPATH));

-- 2.5 Gera script shell de cópia (cola a saída num .sh): renomeia para data_chat_msgid.ext
SELECT 'cp "/caminho/do/backup/' || substr(f.fileID,1,2) || '/' || f.fileID || '" "./export/'
       || strftime('%Y%m%d_%H%M%S', m.ZMESSAGEDATE+978307200, 'unixepoch', 'localtime') || '_'
       || replace(replace(COALESCE(c.ZPARTNERNAME, c.ZCONTACTJID),'/','_'),'"','') || '_'
       || m.Z_PK || '.' || replace(mi.ZMEDIALOCALPATH, rtrim(mi.ZMEDIALOCALPATH, replace(mi.ZMEDIALOCALPATH,'.','')), '')
       || '"' AS cmd
FROM ZWAMESSAGE m
JOIN ZWAMEDIAITEM mi  ON mi.Z_PK = m.ZMEDIAITEM
JOIN ZWACHATSESSION c ON c.Z_PK = m.ZCHATSESSION
JOIN mf.Files f ON f.domain = 'AppDomainGroup-group.net.whatsapp.WhatsApp.shared'
               AND f.relativePath IN (mi.ZMEDIALOCALPATH, 'Message/' || mi.ZMEDIALOCALPATH);

DETACH DATABASE mf;


-- =====================================================================
-- 3. STATUS DE ENTREGA
-- =====================================================================

-- 3.1 Distribuição de ZMESSAGESTATUS por direção (calibre contra mensagens conhecidas)
--     Saída (ZISFROMME=1), referência usual: 0 pendente | 1 enviando | 2 servidor (✓)
--     3 entregue (✓✓) | 4 lida (✓✓ azul) | 5 reproduzida (áudio) | 6 sistema | 7/8 [V]
SELECT ZISFROMME, ZMESSAGESTATUS, COUNT(*) AS qtd,
       MAX(datetime(ZMESSAGEDATE+978307200,'unixepoch','localtime')) AS mais_recente
FROM ZWAMESSAGE GROUP BY ZISFROMME, ZMESSAGESTATUS ORDER BY ZISFROMME, ZMESSAGESTATUS;

-- 3.2 Mensagens enviadas e não entregues/lidas
SELECT m.Z_PK, c.ZPARTNERNAME, datetime(m.ZMESSAGEDATE+978307200,'unixepoch','localtime') AS data,
       m.ZMESSAGESTATUS, substr(m.ZTEXT,1,80) AS texto
FROM ZWAMESSAGE m JOIN ZWACHATSESSION c ON c.Z_PK = m.ZCHATSESSION
WHERE m.ZISFROMME = 1 AND m.ZMESSAGESTATUS < 3 AND m.ZMESSAGETYPE NOT IN (6)
ORDER BY m.ZMESSAGEDATE DESC;

-- 3.3 Recibos por destinatário (entregue/lido com horário) — blob protobuf
--     Decodifique com: python3 wa_carve.py receipts <ChatStorage.sqlite> -o saida/
SELECT mi.ZMESSAGE AS msg_id, length(mi.ZRECEIPTINFO) AS bytes, hex(mi.ZRECEIPTINFO) AS receipt_hex   -- [V]
FROM ZWAMESSAGEINFO mi WHERE mi.ZRECEIPTINFO IS NOT NULL;


-- =====================================================================
-- 4. APAGADAS / VESTÍGIOS DE EXCLUSÃO (lado SQL; o carving binário está no wa_carve.py)
-- =====================================================================

-- 4.1 "Apagada para todos" (revoke): a linha permanece, conteúdo zerado
SELECT m.Z_PK, c.ZPARTNERNAME AS chat, c.ZCONTACTJID,
       datetime(m.ZMESSAGEDATE+978307200,'unixepoch','localtime') AS data,
       CASE m.ZISFROMME WHEN 1 THEN 'EU apaguei' ELSE COALESCE(gm.ZCONTACTNAME, m.ZFROMJID) END AS quem,
       m.ZMESSAGETYPE, m.ZMESSAGESTATUS, m.ZFLAGS, m.ZSTANZAID, m.ZTEXT, m.ZMEDIAITEM   -- [V] ZFLAGS
FROM ZWAMESSAGE m
JOIN ZWACHATSESSION c       ON c.Z_PK = m.ZCHATSESSION
LEFT JOIN ZWAGROUPMEMBER gm ON gm.Z_PK = m.ZGROUPMEMBER
WHERE m.ZMESSAGETYPE = 14
   OR (m.ZTEXT IS NULL AND m.ZMEDIAITEM IS NULL AND m.ZMESSAGETYPE IN (0,1,2,3,7,8,15))
ORDER BY m.ZMESSAGEDATE;
--     -> cruze ZSTANZAID com o CSV do wa_carve.py: a versão anterior da mesma
--        stanza no WAL/freelist costuma conter o texto original.

-- 4.2 Lacunas de Z_PK = linhas fisicamente apagadas ("apagar para mim", limpar chat,
--     mensagens temporárias). A janela temporal localiza o momento do conteúdo removido.
WITH s AS (
  SELECT Z_PK, ZCHATSESSION, ZMESSAGEDATE,
         LAG(Z_PK)         OVER (ORDER BY Z_PK) AS pk_ant,
         LAG(ZMESSAGEDATE) OVER (ORDER BY Z_PK) AS data_ant,
         LAG(ZCHATSESSION) OVER (ORDER BY Z_PK) AS chat_ant
  FROM ZWAMESSAGE)
SELECT pk_ant + 1 AS lacuna_de, Z_PK - 1 AS lacuna_ate, Z_PK - pk_ant - 1 AS qtd_apagadas,
       datetime(data_ant    +978307200,'unixepoch','localtime') AS depois_de,
       datetime(ZMESSAGEDATE+978307200,'unixepoch','localtime') AS antes_de,
       (SELECT ZPARTNERNAME FROM ZWACHATSESSION WHERE Z_PK = chat_ant)     AS chat_antes,
       (SELECT ZPARTNERNAME FROM ZWACHATSESSION WHERE Z_PK = s.ZCHATSESSION) AS chat_depois
FROM s WHERE Z_PK - pk_ant > 1
ORDER BY qtd_apagadas DESC;

-- 4.3 Lacunas no fim da tabela (Z_MAX do Core Data acima do maior Z_PK vivo)
SELECT Z_MAX AS ultimo_pk_emitido, (SELECT MAX(Z_PK) FROM ZWAMESSAGE) AS maior_pk_vivo,
       Z_MAX - (SELECT MAX(Z_PK) FROM ZWAMESSAGE) AS apagadas_no_fim
FROM Z_PRIMARYKEY WHERE Z_NAME = 'WAMessage';

-- 4.4 Eventos de sistema que denunciam exclusão/limpeza/temporárias (tipo 6 e afins)
SELECT m.Z_PK, c.ZPARTNERNAME, datetime(m.ZMESSAGEDATE+978307200,'unixepoch','localtime') AS data,
       m.ZMESSAGETYPE, m.ZGROUPEVENTTYPE, m.ZTEXT                                          -- [V]
FROM ZWAMESSAGE m JOIN ZWACHATSESSION c ON c.Z_PK = m.ZCHATSESSION
WHERE m.ZMESSAGETYPE = 6 ORDER BY m.ZMESSAGEDATE;

-- 4.5 Chats marcados como removidos mas ainda presentes
SELECT Z_PK, ZPARTNERNAME, ZCONTACTJID, ZREMOVED, ZHIDDEN                                  -- [V]
FROM ZWACHATSESSION WHERE ZREMOVED = 1 OR ZHIDDEN = 1;


-- =====================================================================
-- 5. CHAMADAS
-- =====================================================================
-- iOS guarda chamadas em OUTRO arquivo: CallHistory.sqlite (mesmo domínio).
--   fileID no backup: 1b432994e958845fffe8e2f190f26d1511534088
-- Mapeie primeiro (os nomes variam entre versões):
--   SELECT m.name, p.name, p.type FROM sqlite_master m, pragma_table_info(m.name) p
--   WHERE m.type='table' AND m.name LIKE 'ZWA%CALL%' ORDER BY m.name, p.cid;

-- 5.1 Log de chamadas (abra CallHistory.sqlite, ou ATTACH como ch)
SELECT e.Z_PK,
       datetime(e.ZDATE + 978307200, 'unixepoch', 'localtime') AS data,
       e.ZDURATION                                              AS duracao_s,
       CASE a.ZINCOMING WHEN 1 THEN 'recebida' ELSE 'efetuada' END AS direcao,      -- [V]
       a.ZMISSED                                                 AS perdida,        -- [V]
       a.ZVIDEO                                                  AS video,          -- [V]
       e.ZOUTCOME                                                AS outcome,        -- [V] 0 ok | 1 perdida | 2 recusada | 3 ocupada... calibre
       COALESCE(p.ZJIDSTRING, a.ZPEERJIDSTRING)                  AS contato_jid,    -- [V]
       e.ZGROUPCALLCREATORUSERJIDSTRING                          AS criador_grupo,  -- [V]
       e.ZCALLIDSTRING                                           AS call_id
FROM ZWACDCALLEVENT e
LEFT JOIN ZWAAGGREGATECALLEVENT a       ON a.Z_PK = e.Z1CALLEVENTS                  -- [V] nome da FK
LEFT JOIN ZWACDCALLEVENTPARTICIPANT p   ON p.Z1PARTICIPANTS = e.Z_PK                -- [V]
ORDER BY e.ZDATE DESC;

-- 5.2 Vestígios de chamada dentro do ChatStorage (mensagens de sistema de chamada perdida etc.)
--     Use 0.6 para identificar o ZMESSAGETYPE de chamada na sua versão e filtre aqui:
SELECT m.Z_PK, c.ZPARTNERNAME, datetime(m.ZMESSAGEDATE+978307200,'unixepoch','localtime') AS data,
       m.ZISFROMME, m.ZMESSAGETYPE, m.ZTEXT
FROM ZWAMESSAGE m JOIN ZWACHATSESSION c ON c.Z_PK = m.ZCHATSESSION
WHERE m.ZMESSAGETYPE IN (59, 66)      -- [V] ajuste após 0.6
ORDER BY m.ZMESSAGEDATE;
