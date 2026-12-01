-- Run interactively in psql as the site DBA on a new database instance.
CREATE ROLE ambari LOGIN;
\password ambari
CREATE DATABASE ambari OWNER ambari ENCODING 'UTF8' TEMPLATE template0;
CREATE ROLE hive_catalog LOGIN;
\password hive_catalog
CREATE DATABASE hive OWNER hive_catalog ENCODING 'UTF8' TEMPLATE template0;
