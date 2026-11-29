# Definições vivas (produção, 2026-11-28, depois da FOR-221 e da FOR-222)

Capturadas por `pg_get_functiondef` (só leitura de catálogo). Cada arquivo é o texto exato devolvido pelo
banco; o md5 do arquivo bate com `md5(pg_get_functiondef(oid))` de produção. O sandbox da FOR-226 carrega
estes arquivos e confere `md5(prosrc)` contra os valores de produção abaixo.

| Arquivo | md5(pg_get_functiondef) | md5(prosrc) em prod |
|---|---|---|
| buscar_processos_incidente.sql | 67d878aac629866c37bd6c16bbc32826 | 55db9c7bf4204a3dc8d9f9f86350cd4e |
| contar_processos_incidente.sql | f0cf0fc6788b42d1182f4eee3fc27fc0 | 4696903ca6b06563d22dd8a0898cf255 |
| partes_passivas_mais_comuns.sql | 2335a9c06488fa05937d5ee99592cac4 | 47390431892e9de233058cc2366a395c |
| partes_passivas_buscar.sql | 235e58c1f6a85f66dcb75a07251bdf8e | dddff073cb3d69c5f38386396724d6ad |
| merge_legado_processo.sql | 266d1e02ee630f6ea7b30dd26bdb3607 | 39070ea38ec6add6964b2ad9e4621d02 |
| merge_legado_processo_para_cumprimento.sql | 5916a1cb30bd0a9e3b9a6484e7f5d50d | 34114f27bf9c58334701c4cbd5010d60 |
| merge_legado_cumprimento_para_principal.sql | b1a3ce43f8d0224d406f54da7b004fe9 | 6ac58c7897626c57f7522509a36e64d0 |
| merge_legado_incidente.sql | 59d26864c4a07bd50bb04dc66fad6ab6 | 41da182065b1133c06c70746a31ad8d6 |
| _where_processo_incidente_21.sql (21 args, a usada pela grid) | faad396008e3511ddc01be8fc7192cf2 | — |

`_where_processo_incidente` tem mais 2 overloads em produção (16 e 19 args, md5 do def
`772bfe4d5abede5132d83a1086332d78` e `4ec8398441faf069e3bbe720227fca58`). Nenhuma das duas é chamada pela grid
nem é alterada aqui; ficam só registradas.
