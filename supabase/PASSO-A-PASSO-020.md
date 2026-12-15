# Moderadores e termos novos (020): o que fazer

A ordem importa: **primeiro publicar o site, depois rodar o SQL**.

## 1. Publicar o site
GitHub Desktop → Commit → Push. Espere uns 2 minutos e abra `termos.html`: no topo deve aparecer "Versão de 14 de dezembro de 2026".

Até o passo 2, o site continua funcionando como antes. Só a aba Equipe ainda dá erro.

## 2. Rodar o SQL (uma vez só)
Painel do Supabase → **SQL Editor** → **New query** → cole o arquivo `020_moderadores.sql` inteiro → **Run**.
Deve aparecer "Success. No rows returned". Se der erro, nada é gravado: mande o texto do erro.

## 3. Aceitar os termos novos
Ao abrir o site, todos (você também) veem o aviso dos termos atualizados. Clique em **Concordo**.

## Como escolher um moderador
1. A pessoa precisa ter conta, 18 anos ou mais e a **verificação em duas etapas** ligada (Editar perfil).
2. Você: **Moderação → Equipe** → escreva o apelido → **Tornar moderador**.
3. A pessoa recebe um aviso no site. Se já estava com o site aberto, basta atualizar a página.

Para remover: na mesma aba, **Tirar o cargo**. Vale na hora.

## Emergência: tirar todos os moderadores de uma vez
No SQL Editor:
```sql
delete from public.user_roles where role = 'moderator';
```
A conta do dono não é afetada.
