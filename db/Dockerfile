# Database image for ECS: postgres:16 with the tables and sample data added,
# because Fargate can't mount the db/ folder. They load on first start only.
FROM public.ecr.aws/docker/library/postgres:16
COPY 01_schema.sql 02_seed.sql /docker-entrypoint-initdb.d/
