/* ============================================================
   LIMPIEZA PREVIA (para que Figura 1 sea consistente)
   ============================================================ */

DELETE FROM consumo WHERE id_consumo > 11500;           -- Borra pruebas anteriores
UPDATE consumo SET monto = 117 WHERE id_consumo = 10688; -- Restaura valor original
COMMIT;

/* ============================================================
   CASO 1: TRIGGER DE CONSISTENCIA PARA TOTAL_CONSUMOS
   ============================================================ */
CREATE OR REPLACE TRIGGER TRG_TOTAL_CONSUMOS
AFTER INSERT OR UPDATE OR DELETE ON CONSUMO
FOR EACH ROW
BEGIN
    -- ELIMINACIÓN
    IF DELETING THEN
        UPDATE TOTAL_CONSUMOS
           SET MONTO_CONSUMOS = MONTO_CONSUMOS - :OLD.MONTO
         WHERE ID_HUESPED = :OLD.ID_HUESPED;

    -- INSERCIÓN
    ELSIF INSERTING THEN
        UPDATE TOTAL_CONSUMOS
           SET MONTO_CONSUMOS = MONTO_CONSUMOS + :NEW.MONTO
         WHERE ID_HUESPED = :NEW.ID_HUESPED;

        IF SQL%NOTFOUND THEN
            INSERT INTO TOTAL_CONSUMOS (ID_HUESPED, MONTO_CONSUMOS)
            VALUES (:NEW.ID_HUESPED, :NEW.MONTO);
        END IF;

    -- ACTUALIZACIÓN
    ELSIF UPDATING THEN
        IF :OLD.ID_HUESPED = :NEW.ID_HUESPED THEN
            UPDATE TOTAL_CONSUMOS
               SET MONTO_CONSUMOS = MONTO_CONSUMOS - :OLD.MONTO + :NEW.MONTO
             WHERE ID_HUESPED = :NEW.ID_HUESPED;
        ELSE
            UPDATE TOTAL_CONSUMOS
               SET MONTO_CONSUMOS = MONTO_CONSUMOS - :OLD.MONTO
             WHERE ID_HUESPED = :OLD.ID_HUESPED;

            UPDATE TOTAL_CONSUMOS
               SET MONTO_CONSUMOS = MONTO_CONSUMOS + :NEW.MONTO
             WHERE ID_HUESPED = :NEW.ID_HUESPED;
        END IF;
    END IF;
END;
/
SHOW ERRORS TRIGGER TRG_TOTAL_CONSUMOS;


/* ============================================================
   CASO 2: FUNCIONES INDEPENDIENTES
   ============================================================ */

-- FN_GET_AGENCIA: sin ORA-00984 + log con SQLERRM (alineado al ejemplo)
CREATE OR REPLACE FUNCTION FN_GET_AGENCIA(p_id_agencia NUMBER, p_id_huesped NUMBER)
RETURN VARCHAR2
IS
    v_nombre VARCHAR2(100);
    v_msg    VARCHAR2(300);
BEGIN
    SELECT nom_agencia
      INTO v_nombre
      FROM agencia
     WHERE id_agencia = p_id_agencia;

    RETURN v_nombre;

EXCEPTION
    WHEN NO_DATA_FOUND THEN
        v_msg := SUBSTR(
                   'Error en la función FN_AGENCIA: Huésped no registra agencia ID: ' || p_id_huesped
                   || ' | ' || SQLERRM,
                   1, 300
                 );

        INSERT INTO reg_errores (id_error, nomsubprograma, msg_error)
        VALUES (sq_error.NEXTVAL, 'FN_GET_AGENCIA', v_msg);

        RETURN 'NO REGISTRA AGENCIA';

    WHEN OTHERS THEN
        v_msg := SUBSTR(
                   'Error inesperado en FN_AGENCIA ID: ' || p_id_huesped
                   || ' | ' || SQLERRM,
                   1, 300
                 );

        INSERT INTO reg_errores (id_error, nomsubprograma, msg_error)
        VALUES (sq_error.NEXTVAL, 'FN_GET_AGENCIA', v_msg);

        RETURN 'NO REGISTRA AGENCIA';
END;
/
SHOW ERRORS FUNCTION FN_GET_AGENCIA;


-- FN_CONSUMOS_USD: log con SQLERRM (si no hay consumos)
CREATE OR REPLACE FUNCTION FN_CONSUMOS_USD(p_id_hue NUMBER)
RETURN NUMBER
IS
    v_monto NUMBER;
    v_msg   VARCHAR2(300);
BEGIN
    SELECT monto_consumos
      INTO v_monto
      FROM total_consumos
     WHERE id_huesped = p_id_hue;

    RETURN NVL(v_monto, 0);

EXCEPTION
    WHEN NO_DATA_FOUND THEN
        v_msg := SUBSTR(
                   'Error en la función FN_CONSUMOS: No se encontraron consumos para el ID: ' || p_id_hue
                   || ' | ' || SQLERRM,
                   1, 300
                 );

        INSERT INTO reg_errores (id_error, nomsubprograma, msg_error)
        VALUES (sq_error.NEXTVAL, 'FN_CONSUMOS_USD', v_msg);

        RETURN 0;

    WHEN OTHERS THEN
        v_msg := SUBSTR(
                   'Error inesperado en FN_CONSUMOS ID: ' || p_id_hue
                   || ' | ' || SQLERRM,
                   1, 300
                 );

        INSERT INTO reg_errores (id_error, nomsubprograma, msg_error)
        VALUES (sq_error.NEXTVAL, 'FN_CONSUMOS_USD', v_msg);

        RETURN 0;
END;
/
SHOW ERRORS FUNCTION FN_CONSUMOS_USD;


/* ============================================================
   CASO 2: PACKAGE COBRANZA (SPEC + BODY)
   ============================================================ */

CREATE OR REPLACE PACKAGE PK_COBRANZA AS
  PROCEDURE SP_CIERRE_DIARIO(p_fecha DATE, p_tipo_cambio NUMBER);
END PK_COBRANZA;
/
SHOW ERRORS PACKAGE PK_COBRANZA;


CREATE OR REPLACE PACKAGE BODY PK_COBRANZA AS

    -- Tours (mantengo tu lógica original: suma valor_tour; no multiplico por num_personas para no cambiar tus resultados)
    FUNCTION FN_TOURS_USD(p_id_hue NUMBER) RETURN NUMBER IS
        v_total NUMBER;
    BEGIN
        SELECT SUM(t.valor_tour)
          INTO v_total
          FROM huesped_tour ht
          JOIN tour t ON ht.id_tour = t.id_tour
         WHERE ht.id_huesped = p_id_hue;

        RETURN NVL(v_total, 0);
    EXCEPTION
        WHEN NO_DATA_FOUND THEN
            RETURN 0;
        WHEN OTHERS THEN
            RETURN 0;
    END FN_TOURS_USD;


    PROCEDURE SP_CIERRE_DIARIO(p_fecha DATE, p_tipo_cambio NUMBER) IS
        -- CONSTANTES
        v_cargo_fijo_clp   CONSTANT NUMBER := 35000;
        v_agencia_vip      CONSTANT VARCHAR2(30) := 'VIAJES ALBERTI';
        v_pct_vip          CONSTANT NUMBER := 0.12;

        -- CURSOR: huéspedes con salida en p_fecha
        CURSOR c_salidas IS
            SELECT h.id_huesped,
                   SUBSTR(h.appat_huesped || ' ' || h.apmat_huesped || ' ' || h.nom_huesped, 1, 60) AS nom_completo,
                   h.id_agencia,
                   NVL((
                       SELECT SUM((hab.valor_habitacion + hab.valor_minibar) * r.estadia)
                         FROM reserva r
                         JOIN detalle_reserva dr ON r.id_reserva = dr.id_reserva
                         JOIN habitacion hab     ON dr.id_habitacion = hab.id_habitacion
                        WHERE r.id_huesped = h.id_huesped
                          AND TRUNC(r.ingreso + r.estadia) = TRUNC(p_fecha)
                   ), 0) AS m_alojamiento
              FROM huesped h
             WHERE EXISTS (
                 SELECT 1
                   FROM reserva res
                  WHERE res.id_huesped = h.id_huesped
                    AND TRUNC(res.ingreso + res.estadia) = TRUNC(p_fecha)
             )
             ORDER BY h.appat_huesped, h.apmat_huesped, h.nom_huesped;

        -- VARIABLES
        v_agencia_nom    VARCHAR2(100);
        v_cons_usd       NUMBER;
        v_tours_usd      NUMBER;
        v_subtot_usd     NUMBER;
        v_desc_age       NUMBER;

        -- TRAMOS CONSUMOS
        v_cons_clp       NUMBER;
        v_pct_tramo      NUMBER := 0;
        v_desc_cons_usd  NUMBER := 0;

    BEGIN
        -- Limpieza (según tu requisito actual)
        EXECUTE IMMEDIATE 'TRUNCATE TABLE detalle_diario_huespedes';
        DELETE FROM reg_errores;
        COMMIT;

        FOR reg IN c_salidas LOOP
            v_agencia_nom := FN_GET_AGENCIA(reg.id_agencia, reg.id_huesped);
            v_cons_usd    := FN_CONSUMOS_USD(reg.id_huesped);
            v_tours_usd   := FN_TOURS_USD(reg.id_huesped);

            -- Consumos CLP para buscar tramo
            v_cons_clp := ROUND(v_cons_usd * p_tipo_cambio);

            -- Obtener % tramo
            BEGIN
                SELECT pct
                  INTO v_pct_tramo
                  FROM tramos_consumos
                 WHERE v_cons_usd BETWEEN vmin_tramo AND vmax_tramo;
            EXCEPTION
                WHEN NO_DATA_FOUND THEN
                    v_pct_tramo := 0;
            END;

            -- Descuento consumos (USD). pct en TRAMOS_CONSUMOS se asume tipo 10.00 => /100
            v_desc_cons_usd := v_cons_usd * v_pct_tramo;

            -- Subtotal USD: (alojamiento + 35000) en USD + consumos + tours
            v_subtot_usd := ((reg.m_alojamiento + v_cargo_fijo_clp) / p_tipo_cambio) + v_cons_usd + v_tours_usd;

            -- Descuento Agencia (VIP)
            IF v_agencia_nom = v_agencia_vip THEN
                v_desc_age := v_subtot_usd * v_pct_vip;
            ELSE
                v_desc_age := 0;
            END IF;

            INSERT INTO detalle_diario_huespedes (
                id_huesped, nombre, agencia, alojamiento, consumos, tours,
                subtotal_pago, descuento_consumos, descuentos_agencia, total
            )
            VALUES (
                reg.id_huesped,
                reg.nom_completo,
                v_agencia_nom,
                ROUND(reg.m_alojamiento),
                v_cons_clp,
                ROUND(v_tours_usd * p_tipo_cambio),
                ROUND(v_subtot_usd * p_tipo_cambio),
                ROUND(v_desc_cons_usd * p_tipo_cambio),
                ROUND(v_desc_age * p_tipo_cambio),
                ROUND((v_subtot_usd - v_desc_cons_usd - v_desc_age) * p_tipo_cambio)
            );
        END LOOP;

        COMMIT;
    END SP_CIERRE_DIARIO;

END PK_COBRANZA;
/
SHOW ERRORS PACKAGE BODY PK_COBRANZA;


/* ============================================================
   FIGURA 1: ESTADO INICIAL
   ============================================================ */
PROMPT >>> FIGURA 1: ESTADO INICIAL <<<
TRUNCATE TABLE total_consumos;
INSERT INTO total_consumos
SELECT id_huesped, SUM(monto)
  FROM consumo
 GROUP BY id_huesped;
COMMIT;

SELECT * FROM consumo
 WHERE id_huesped BETWEEN 340003 AND 340009
 ORDER BY id_consumo DESC;

SELECT * FROM total_consumos
 WHERE id_huesped BETWEEN 340003 AND 340009
 ORDER BY id_huesped;


/* ============================================================
   FIGURA 2: TRAS CAMBIOS CASO 1
   ============================================================ */
PROMPT >>> FIGURA 2: TRAS CAMBIOS CASO 1 <<<
DECLARE
    v_max_id NUMBER;
BEGIN
    SELECT MAX(id_consumo) INTO v_max_id FROM consumo;

    INSERT INTO consumo (id_consumo, id_reserva, id_huesped, monto)
    VALUES (v_max_id + 1, 1587, 340006, 150);

    DELETE FROM consumo WHERE id_consumo = 11473;

    UPDATE consumo SET monto = 95 WHERE id_consumo = 10688;

    COMMIT;
END;
/

SELECT * FROM consumo
 WHERE id_huesped BETWEEN 340003 AND 340009
 ORDER BY id_consumo DESC;

SELECT * FROM total_consumos
 WHERE id_huesped BETWEEN 340003 AND 340009
 ORDER BY id_huesped;


/* ============================================================
   EJECUCIÓN: CIERRE DIARIO
   ============================================================ */
SET SERVEROUTPUT ON;
SET LINESIZE 400;
SET PAGESIZE 100;

COLUMN nombre FORMAT A30;
COLUMN agencia FORMAT A20;

COLUMN alojamiento FORMAT 999,999;
COLUMN consumos FORMAT 999,999;
COLUMN tours FORMAT 999,999;
COLUMN subtotal_pago FORMAT 999,999,999;
COLUMN descuento_consumos FORMAT 999,999,999;
COLUMN descuentos_agencia FORMAT 999,999,999;
COLUMN total FORMAT 999,999,999;

COLUMN id_error FORMAT 999;
COLUMN nomsubprograma FORMAT A15;
COLUMN msg_error FORMAT A65;

EXEC PK_COBRANZA.SP_CIERRE_DIARIO(TO_DATE('18/08/2021','DD/MM/YYYY'), 915);


/* ============================================================
   FIGURA 3: DETALLE FINAL (resumen corto como tu figura)
   ============================================================ */
PROMPT >>> FIGURA 3: DETALLE FINAL <<<
SELECT id_huesped, nombre, agencia, alojamiento, consumos, tours, total
  FROM detalle_diario_huespedes
 ORDER BY nombre;


/* ============================================================
   (EXTRA) DETALLE COMPLETO CON TODAS LAS COLUMNAS (10)
   ============================================================ */
PROMPT >>> DETALLE COMPLETO (10 columnas) <<<
SELECT id_huesped, nombre, agencia, alojamiento, consumos, tours,
       subtotal_pago, descuento_consumos, descuentos_agencia, total
  FROM detalle_diario_huespedes
 ORDER BY nombre;


/* ============================================================
   FIGURA 4: REGISTRO DE ERRORES
   ============================================================ */
PROMPT >>> FIGURA 4: REGISTRO DE ERRORES <<<
SELECT id_error, nomsubprograma, msg_error
  FROM reg_errores
 ORDER BY id_error;
 
 