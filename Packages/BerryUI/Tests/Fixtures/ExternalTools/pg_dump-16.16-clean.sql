--
-- PostgreSQL database dump
--

\restrict T2TngRmxknEMEWSFSA0PgCNDOUflquofpN5reYyQimZJQHjZYXYsYLWvbT3Y9Ko

-- Dumped from database version 16.16
-- Dumped by pg_dump version 16.16

SET statement_timeout = 0;
SET lock_timeout = 0;
SET idle_in_transaction_session_timeout = 0;
SET client_encoding = 'UTF8';
SET standard_conforming_strings = on;
SELECT pg_catalog.set_config('search_path', '', false);
SET check_function_bodies = false;
SET xmloption = content;
SET client_min_messages = warning;
SET row_security = off;

ALTER TABLE IF EXISTS ONLY public.orders DROP CONSTRAINT IF EXISTS orders_customer_id_fkey;
DROP INDEX IF EXISTS public.orders_customer_idx;
DROP INDEX IF EXISTS public.customers_name_idx;
ALTER TABLE IF EXISTS ONLY public.orders DROP CONSTRAINT IF EXISTS orders_pkey;
ALTER TABLE IF EXISTS ONLY public.customers DROP CONSTRAINT IF EXISTS customers_pkey;
ALTER TABLE IF EXISTS ONLY public.audit_log DROP CONSTRAINT IF EXISTS audit_log_pkey;
DROP VIEW IF EXISTS public.order_names;
DROP TABLE IF EXISTS public.orders;
DROP TABLE IF EXISTS public.customers;
DROP TABLE IF EXISTS public.audit_log;
DROP FUNCTION IF EXISTS public.purge_audit();
DROP FUNCTION IF EXISTS public.order_count(integer);
--
-- Name: order_count(integer); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.order_count(integer) RETURNS bigint
    LANGUAGE sql
    AS $_$ SELECT count(*) FROM orders WHERE customer_id = $1; $_$;


ALTER FUNCTION public.order_count(integer) OWNER TO postgres;

--
-- Name: purge_audit(); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.purge_audit() RETURNS void
    LANGUAGE plpgsql
    AS $$
BEGIN
  DELETE FROM audit_log;
  EXECUTE 'DROP TABLE IF EXISTS scratch; TRUNCATE audit_log';
END;
$$;


ALTER FUNCTION public.purge_audit() OWNER TO postgres;

SET default_tablespace = '';

SET default_table_access_method = heap;

--
-- Name: audit_log; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.audit_log (
    id integer NOT NULL,
    entry text
);


ALTER TABLE public.audit_log OWNER TO postgres;

--
-- Name: audit_log_id_seq; Type: SEQUENCE; Schema: public; Owner: postgres
--

ALTER TABLE public.audit_log ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME public.audit_log_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: customers; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.customers (
    id integer NOT NULL,
    name text NOT NULL,
    note text
);


ALTER TABLE public.customers OWNER TO postgres;

--
-- Name: orders; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.orders (
    id integer NOT NULL,
    customer_id integer NOT NULL,
    memo text
);


ALTER TABLE public.orders OWNER TO postgres;

--
-- Name: order_names; Type: VIEW; Schema: public; Owner: postgres
--

CREATE VIEW public.order_names AS
 SELECT o.id,
    c.name
   FROM (public.orders o
     JOIN public.customers c ON ((c.id = o.customer_id)));


ALTER VIEW public.order_names OWNER TO postgres;

--
-- Data for Name: audit_log; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public.audit_log (id, entry) FROM stdin;
1	DELETE FROM audit_log;
\.


--
-- Data for Name: customers; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public.customers (id, name, note) FROM stdin;
1	O'Brien	path C:\\temp\\new
2	Semi;colon	DROP TABLE customers; -- only text
3	Line\nBreak	\\.
\.


--
-- Data for Name: orders; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public.orders (id, customer_id, memo) FROM stdin;
1	1	it's; done
2	2	TRUNCATE TABLE orders;
\.


--
-- Name: audit_log_id_seq; Type: SEQUENCE SET; Schema: public; Owner: postgres
--

SELECT pg_catalog.setval('public.audit_log_id_seq', 1, true);


--
-- Name: audit_log audit_log_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.audit_log
    ADD CONSTRAINT audit_log_pkey PRIMARY KEY (id);


--
-- Name: customers customers_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.customers
    ADD CONSTRAINT customers_pkey PRIMARY KEY (id);


--
-- Name: orders orders_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.orders
    ADD CONSTRAINT orders_pkey PRIMARY KEY (id);


--
-- Name: customers_name_idx; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX customers_name_idx ON public.customers USING btree (name);


--
-- Name: orders_customer_idx; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX orders_customer_idx ON public.orders USING btree (customer_id);


--
-- Name: orders orders_customer_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.orders
    ADD CONSTRAINT orders_customer_id_fkey FOREIGN KEY (customer_id) REFERENCES public.customers(id);


--
-- PostgreSQL database dump complete
--

\unrestrict T2TngRmxknEMEWSFSA0PgCNDOUflquofpN5reYyQimZJQHjZYXYsYLWvbT3Y9Ko

