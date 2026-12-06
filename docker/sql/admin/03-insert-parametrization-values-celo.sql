/* ============================================================
   CATÁLOGO DE SETTINGS - MÓDULO CELO
   SQL SERVER 2025

   IMPORTANTE:
   - No relaciona los settings con tenants.
   - No inserta registros en setting_values.
   - Solo crea el grupo y las definiciones centrales.
   ============================================================ */

SET NOCOUNT ON;
SET XACT_ABORT ON;
-- Requeridos por SQL Server para insertar en tablas con indices filtrados,
-- columnas computadas o indices sobre vistas (evita el error 1934).
SET QUOTED_IDENTIFIER ON;
SET ANSI_NULLS ON;
SET ANSI_PADDING ON;
SET ANSI_WARNINGS ON;
SET ARITHABORT ON;
SET CONCAT_NULL_YIELDS_NULL ON;
SET NUMERIC_ROUNDABORT OFF;

BEGIN TRY

    BEGIN TRANSACTION;

    /* ========================================================
       0. VERIFICACIONES PREVIAS Y AUTOCORRECCION DEL CHECK
       ======================================================== */

    IF OBJECT_ID(N'dbo.setting_groups', N'U') IS NULL
        OR OBJECT_ID(N'dbo.setting_definitions', N'U') IS NULL
        OR OBJECT_ID(N'dbo.features', N'U') IS NULL
        OR OBJECT_ID(N'dbo.rule_definitions', N'U') IS NULL
        THROW 50001, N'Faltan tablas del catalogo (setting_groups, setting_definitions, features o rule_definitions). Ejecute primero el script de esquema.', 1;

    /*
       Las columnas default_value (setting_definitions) y value (setting_values)
       guardan JSON ESCALAR (30, true, "png,jpg", null...). ISJSON(x) sin segundo
       argumento solo acepta objetos/arreglos y rechaza escalares (error 547).
       Se recrean ambos CHECK con ISJSON(x, VALUE). Es idempotente: si ya estan
       corregidos no hace nada, y los datos existentes siguen siendo validos
       porque la nueva regla es mas amplia que la anterior.
    */
    DECLARE @ckTargets TABLE
    (
        n INT IDENTITY(1,1) PRIMARY KEY,
        table_name SYSNAME NOT NULL,
        constraint_name SYSNAME NOT NULL,
        column_name SYSNAME NOT NULL,
        allow_null BIT NOT NULL
    );

    INSERT INTO @ckTargets (table_name, constraint_name, column_name, allow_null)
    VALUES
        (N'setting_definitions', N'CK_setting_definitions_default_value_json', N'default_value', 1),
        (N'setting_values',      N'CK_setting_values_value_json',               N'value',         0);

    DECLARE @ckI INT = 1;
    DECLARE @ckMax INT = (SELECT MAX(n) FROM @ckTargets);
    DECLARE @ckTbl SYSNAME;
    DECLARE @ckName SYSNAME;
    DECLARE @ckCol SYSNAME;
    DECLARE @ckAllowNull BIT;
    DECLARE @ckDef NVARCHAR(MAX);
    DECLARE @ckNew NVARCHAR(MAX);
    DECLARE @ckSql NVARCHAR(MAX);
    DECLARE @ckProbe NVARCHAR(400);

    WHILE @ckI <= @ckMax
    BEGIN
        SELECT @ckTbl = table_name,
               @ckName = constraint_name,
               @ckCol = column_name,
               @ckAllowNull = allow_null
        FROM @ckTargets
        WHERE n = @ckI;

        SET @ckDef = NULL;

        SELECT @ckDef = cc.definition
        FROM sys.check_constraints AS cc
        WHERE cc.parent_object_id = OBJECT_ID(N'dbo.' + @ckTbl)
          AND cc.name = @ckName;

        -- Texto que solo existe cuando el CHECK ya usa ISJSON(columna, VALUE)
        SET @ckProbe = UPPER(N'ISJSON(' + QUOTENAME(@ckCol) + N',');

        IF @ckDef IS NOT NULL
           AND CHARINDEX(@ckProbe, REPLACE(UPPER(@ckDef), N' ', N'')) = 0
        BEGIN
            SET @ckNew = REPLACE(@ckDef COLLATE Latin1_General_CI_AS,
                                 N'isjson(' + QUOTENAME(@ckCol) + N')',
                                 N'isjson(' + QUOTENAME(@ckCol) + N',VALUE)');

            IF CHARINDEX(@ckProbe, REPLACE(UPPER(@ckNew), N' ', N'')) = 0
                SET @ckNew = CASE WHEN @ckAllowNull = 1
                    THEN N'(' + QUOTENAME(@ckCol) + N' IS NULL OR ISJSON(' + QUOTENAME(@ckCol) + N',VALUE)=(1))'
                    ELSE N'(ISJSON(' + QUOTENAME(@ckCol) + N',VALUE)=(1))'
                END;

            SET @ckSql =
                  N'ALTER TABLE dbo.' + QUOTENAME(@ckTbl) + N' DROP CONSTRAINT ' + QUOTENAME(@ckName) + N'; '
                + N'ALTER TABLE dbo.' + QUOTENAME(@ckTbl) + N' WITH CHECK ADD CONSTRAINT ' + QUOTENAME(@ckName)
                + N' CHECK ' + @ckNew + N';';

            EXEC sys.sp_executesql @ckSql;

            -- Confirma que el CHECK quedo corregido; si no, aborta con mensaje claro.
            SET @ckDef = NULL;

            SELECT @ckDef = cc.definition
            FROM sys.check_constraints AS cc
            WHERE cc.parent_object_id = OBJECT_ID(N'dbo.' + @ckTbl)
              AND cc.name = @ckName;

            IF @ckDef IS NULL
               OR CHARINDEX(@ckProbe, REPLACE(UPPER(@ckDef), N' ', N'')) = 0
                THROW 50003, N'No se pudo corregir un CHECK de JSON (setting_definitions.default_value o setting_values.value) para aceptar JSON escalar.', 1;
        END;

        SET @ckI += 1;
    END;

    /* ========================================================
       1. SETTING GROUP
       ======================================================== */

    IF NOT EXISTS
    (
        SELECT 1
        FROM setting_groups
        WHERE code = 'CELO'
    )
    BEGIN
        INSERT INTO setting_groups
        (
            code,
            name,
            description,
            is_active,
            created_at,
            updated_at
        )
        VALUES
        (
            'CELO',
            'Celo',
            'Configuraciones dinámicas utilizadas para determinar el ciclo estral y el estado reproductivo de las vacas.',
            1,
            SYSUTCDATETIME(),
            SYSUTCDATETIME()
        );
    END;


    /* ========================================================
       2. OBTENER ID DEL GRUPO
       ======================================================== */

    DECLARE @SettingGroupId INT;

    SELECT @SettingGroupId = id
    FROM setting_groups
    WHERE code = 'CELO';

    IF @SettingGroupId IS NULL
        THROW 50002, N'No se pudo obtener el setting_group (CELO). Revise el INSERT del grupo.', 1;


    /* ========================================================
       3. DuracionCicloDias
       ======================================================== */

    IF NOT EXISTS
    (
        SELECT 1
        FROM setting_definitions
        WHERE setting_group_id = @SettingGroupId
          AND code = 'DURACION_CICLO_DIAS'
    )
    BEGIN
        INSERT INTO setting_definitions
        (
            setting_group_id,
            code,
            name,
            description,
            data_type,
            default_value,
            validation_schema,
            is_required,
            is_sensitive,
            is_active,
            created_at,
            updated_at
        )
        VALUES
        (
            @SettingGroupId,
            'DURACION_CICLO_DIAS',
            'Duración del ciclo estral',
            'Duración estándar del ciclo estral, expresada en días entre un celo y el siguiente.',
            'INT',
            N'21',
            N'{"minimum":1,"maximum":365}',
            0,
            0,
            1,
            SYSUTCDATETIME(),
            SYSUTCDATETIME()
        );
    END;


    /* ========================================================
       4. DiasEnCelo
       ======================================================== */

    IF NOT EXISTS
    (
        SELECT 1
        FROM setting_definitions
        WHERE setting_group_id = @SettingGroupId
          AND code = 'DIAS_EN_CELO'
    )
    BEGIN
        INSERT INTO setting_definitions
        (
            setting_group_id,
            code,
            name,
            description,
            data_type,
            default_value,
            validation_schema,
            is_required,
            is_sensitive,
            is_active,
            created_at,
            updated_at
        )
        VALUES
        (
            @SettingGroupId,
            'DIAS_EN_CELO',
            'Días en celo',
            'Cantidad de días posteriores al último celo registrado durante los cuales la vaca se considera En celo.',
            'INT',
            N'2',
            N'{"minimum":1,"maximum":30}',
            0,
            0,
            1,
            SYSUTCDATETIME(),
            SYSUTCDATETIME()
        );
    END;


    /* ========================================================
       5. DiasProximo
       ======================================================== */

    IF NOT EXISTS
    (
        SELECT 1
        FROM setting_definitions
        WHERE setting_group_id = @SettingGroupId
          AND code = 'DIAS_PROXIMO'
    )
    BEGIN
        INSERT INTO setting_definitions
        (
            setting_group_id,
            code,
            name,
            description,
            data_type,
            default_value,
            validation_schema,
            is_required,
            is_sensitive,
            is_active,
            created_at,
            updated_at
        )
        VALUES
        (
            @SettingGroupId,
            'DIAS_PROXIMO',
            'Días para próximo celo',
            'Ventana de días antes del próximo celo esperado durante la cual la vaca se considera Próxima.',
            'INT',
            N'3',
            N'{"minimum":1,"maximum":30}',
            0,
            0,
            1,
            SYSUTCDATETIME(),
            SYSUTCDATETIME()
        );
    END;


    /* ========================================================
       6. CONFIRMAR TRANSACCIÓN
       ======================================================== */

    COMMIT TRANSACTION;

    PRINT 'Settings del módulo CELO insertados correctamente.';

END TRY
BEGIN CATCH

    IF XACT_STATE() <> 0
        ROLLBACK TRANSACTION;

    THROW;

END CATCH;


/* ============================================================
   VERIFICACIÓN
   ============================================================ */

SELECT
    sg.code AS setting_group,
    sd.code,
    sd.name,
    sd.data_type,
    sd.default_value,
    sd.validation_schema
FROM setting_groups sg
INNER JOIN setting_definitions sd
    ON sd.setting_group_id = sg.id
WHERE sg.code = 'CELO'
ORDER BY sd.id;