-- 首次启动 Postgres 时自动创建业务库。
-- 仅在数据目录为空(第一次 initdb)时执行;已有数据时不会触发,需手动:
--   docker exec postgres15 createdb -U postgres n8n
CREATE DATABASE n8n;
