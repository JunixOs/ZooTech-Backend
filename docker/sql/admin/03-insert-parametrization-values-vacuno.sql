/* ============================================================
   ZOOTECH - CATÁLOGO CENTRALIZADO DE PARÁMETROS
   MÓDULO: VACUNOS
   MOTOR: SQL SERVER 2025

   IMPORTANTE:
   - Este script NO crea relaciones con tenants.
   - Este script NO inserta tenant_features,
     setting_values ni tenant_business_rules.
   - Solo registra las DEFINICIONES/CATÁLOGOS centrales.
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

    /*
       Grupo que contiene todas las configuraciones
       dinámicas relacionadas con el módulo de Vacunos.
    */

    IF NOT EXISTS (
        SELECT 1
        FROM setting_groups
        WHERE code = 'VACUNOS'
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
            'VACUNOS',
            'Vacunos',
            'Configuraciones dinámicas del módulo de gestión de vacunos.',
            1,
            SYSUTCDATETIME(),
            SYSUTCDATETIME()
        );
    END;


    /* ========================================================
       2. SETTING DEFINITIONS
       ======================================================== */

    DECLARE @SettingGroupId INT;

    SELECT @SettingGroupId = id
    FROM setting_groups
    WHERE code = 'VACUNOS';

    IF @SettingGroupId IS NULL
        THROW 50002, N'No se pudo obtener el setting_group (VACUNOS). Revise el INSERT del grupo.', 1;


    /*
       S01 - Ventana de filtrado por defecto
    */
    IF NOT EXISTS (
        SELECT 1
        FROM setting_definitions
        WHERE setting_group_id = @SettingGroupId
          AND code = 'VACUNOS_DEFAULT_FILTER_DAYS'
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
            'VACUNOS_DEFAULT_FILTER_DAYS',
            'Días de filtro por defecto',
            'Cantidad de días hacia atrás usados como ventana de filtro cuando no se especifican fechas.',
            'INT',
            N'30',
            N'{"minimum":1,"maximum":365}',
            0,
            0,
            1,
            SYSUTCDATETIME(),
            SYSUTCDATETIME()
        );
    END;


    /* S02 */
    IF NOT EXISTS (
        SELECT 1 FROM setting_definitions
        WHERE setting_group_id = @SettingGroupId
          AND code = 'VACUNOS_ARBOL_MIN_NIVELES'
    )
    BEGIN
        INSERT INTO setting_definitions
        (
            setting_group_id, code, name, description,
            data_type, default_value, validation_schema,
            is_required, is_sensitive, is_active,
            created_at, updated_at
        )
        VALUES
        (
            @SettingGroupId,
            'VACUNOS_ARBOL_MIN_NIVELES',
            'Niveles mínimos del árbol genealógico',
            'Cantidad mínima de niveles permitidos al consultar el árbol genealógico.',
            'INT',
            N'1',
            N'{"minimum":1,"maximum":10}',
            0, 0, 1,
            SYSUTCDATETIME(), SYSUTCDATETIME()
        );
    END;


    /* S03 */
    IF NOT EXISTS (
        SELECT 1 FROM setting_definitions
        WHERE setting_group_id = @SettingGroupId
          AND code = 'VACUNOS_ARBOL_MAX_NIVELES'
    )
    BEGIN
        INSERT INTO setting_definitions
        (
            setting_group_id, code, name, description,
            data_type, default_value, validation_schema,
            is_required, is_sensitive, is_active,
            created_at, updated_at
        )
        VALUES
        (
            @SettingGroupId,
            'VACUNOS_ARBOL_MAX_NIVELES',
            'Niveles máximos del árbol genealógico',
            'Cantidad máxima de niveles permitidos al consultar el árbol genealógico.',
            'INT',
            N'4',
            N'{"minimum":1,"maximum":20}',
            0, 0, 1,
            SYSUTCDATETIME(), SYSUTCDATETIME()
        );
    END;


    /* S04 */
    IF NOT EXISTS (
        SELECT 1 FROM setting_definitions
        WHERE setting_group_id = @SettingGroupId
          AND code = 'VACUNOS_CODIGO_MAX_LENGTH'
    )
    BEGIN
        INSERT INTO setting_definitions
        (
            setting_group_id, code, name, description,
            data_type, default_value, validation_schema,
            is_required, is_sensitive, is_active,
            created_at, updated_at
        )
        VALUES
        (
            @SettingGroupId,
            'VACUNOS_CODIGO_MAX_LENGTH',
            'Longitud máxima del código',
            'Longitud máxima permitida para el campo Código del vacuno.',
            'INT',
            N'15',
            N'{"minimum":1,"maximum":50}',
            0, 0, 1,
            SYSUTCDATETIME(), SYSUTCDATETIME()
        );
    END;


    /* S05 */
    IF NOT EXISTS (
        SELECT 1 FROM setting_definitions
        WHERE setting_group_id = @SettingGroupId
          AND code = 'VACUNOS_INPUT_MAX_LENGTH'
    )
    BEGIN
        INSERT INTO setting_definitions
        (
            setting_group_id, code, name, description,
            data_type, default_value, validation_schema,
            is_required, is_sensitive, is_active,
            created_at, updated_at
        )
        VALUES
        (
            @SettingGroupId,
            'VACUNOS_INPUT_MAX_LENGTH',
            'Longitud máxima de entradas de texto',
            'Longitud máxima para campos de texto general como nombre, color y granja.',
            'INT',
            N'15',
            N'{"minimum":1,"maximum":100}',
            0, 0, 1,
            SYSUTCDATETIME(), SYSUTCDATETIME()
        );
    END;


    /* S06 */
    IF NOT EXISTS (
        SELECT 1 FROM setting_definitions
        WHERE setting_group_id = @SettingGroupId
          AND code = 'VACUNOS_OBSERVACIONES_MAX_LENGTH'
    )
    BEGIN
        INSERT INTO setting_definitions
        (
            setting_group_id, code, name, description,
            data_type, default_value, validation_schema,
            is_required, is_sensitive, is_active,
            created_at, updated_at
        )
        VALUES
        (
            @SettingGroupId,
            'VACUNOS_OBSERVACIONES_MAX_LENGTH',
            'Longitud máxima de observaciones',
            'Longitud máxima en caracteres del campo Observaciones.',
            'INT',
            N'150',
            N'{"minimum":1,"maximum":1000}',
            0, 0, 1,
            SYSUTCDATETIME(), SYSUTCDATETIME()
        );
    END;


    /* S07 */
    IF NOT EXISTS (
        SELECT 1 FROM setting_definitions
        WHERE setting_group_id = @SettingGroupId
          AND code = 'VACUNOS_OBSERVACIONES_MAX_WORDS'
    )
    BEGIN
        INSERT INTO setting_definitions
        (
            setting_group_id, code, name, description,
            data_type, default_value, validation_schema,
            is_required, is_sensitive, is_active,
            created_at, updated_at
        )
        VALUES
        (
            @SettingGroupId,
            'VACUNOS_OBSERVACIONES_MAX_WORDS',
            'Máximo de palabras en observaciones',
            'Cantidad máxima de palabras permitidas en el campo Observaciones.',
            'INT',
            N'30',
            N'{"minimum":1,"maximum":500}',
            0, 0, 1,
            SYSUTCDATETIME(), SYSUTCDATETIME()
        );
    END;


    /* S08 */
    IF NOT EXISTS (
        SELECT 1 FROM setting_definitions
        WHERE setting_group_id = @SettingGroupId
          AND code = 'VACUNOS_FOTO_FORMATOS_PERMITIDOS'
    )
    BEGIN
        INSERT INTO setting_definitions
        (
            setting_group_id, code, name, description,
            data_type, default_value,
            is_required, is_sensitive, is_active,
            created_at, updated_at
        )
        VALUES
        (
            @SettingGroupId,
            'VACUNOS_FOTO_FORMATOS_PERMITIDOS',
            'Formatos de foto permitidos',
            'Formatos de imagen permitidos para la foto referencial del vacuno, almacenados como CSV.',
            'STRING',
            N'"png,jpg"',
            0, 0, 1,
            SYSUTCDATETIME(), SYSUTCDATETIME()
        );
    END;


    /* S09 */
    IF NOT EXISTS (
        SELECT 1 FROM setting_definitions
        WHERE setting_group_id = @SettingGroupId
          AND code = 'VACUNOS_CODIGO_UPPERCASE_REQUIRED'
    )
    BEGIN
        INSERT INTO setting_definitions
        (
            setting_group_id, code, name, description,
            data_type, default_value,
            is_required, is_sensitive, is_active,
            created_at, updated_at
        )
        VALUES
        (
            @SettingGroupId,
            'VACUNOS_CODIGO_UPPERCASE_REQUIRED',
            'Código en mayúsculas',
            'Indica si todos los códigos de vacunos deben almacenarse en mayúsculas.',
            'BOOL',
            N'true',
            0, 0, 1,
            SYSUTCDATETIME(), SYSUTCDATETIME()
        );
    END;


    /* S10 */
    IF NOT EXISTS (
        SELECT 1 FROM setting_definitions
        WHERE setting_group_id = @SettingGroupId
          AND code = 'VACUNOS_REPORTE_FORMATOS_DESCARGA'
    )
    BEGIN
        INSERT INTO setting_definitions
        (
            setting_group_id, code, name, description,
            data_type, default_value,
            is_required, is_sensitive, is_active,
            created_at, updated_at
        )
        VALUES
        (
            @SettingGroupId,
            'VACUNOS_REPORTE_FORMATOS_DESCARGA',
            'Formatos de descarga de reportes',
            'Formatos disponibles para descargar reportes, almacenados como CSV de extensiones.',
            'STRING',
            N'"xlsx,pdf"',
            0, 0, 1,
            SYSUTCDATETIME(), SYSUTCDATETIME()
        );
    END;


    /* S11 */
    IF NOT EXISTS (
        SELECT 1 FROM setting_definitions
        WHERE setting_group_id = @SettingGroupId
          AND code = 'VACUNOS_ELIMINACION_UNDO_SECONDS'
    )
    BEGIN
        INSERT INTO setting_definitions
        (
            setting_group_id, code, name, description,
            data_type, default_value, validation_schema,
            is_required, is_sensitive, is_active,
            created_at, updated_at
        )
        VALUES
        (
            @SettingGroupId,
            'VACUNOS_ELIMINACION_UNDO_SECONDS',
            'Tiempo para deshacer eliminación',
            'Segundos disponibles para deshacer una eliminación mediante soft-delete.',
            'INT',
            N'5',
            N'{"minimum":1,"maximum":30}',
            0, 0, 1,
            SYSUTCDATETIME(), SYSUTCDATETIME()
        );
    END;


    /* S12 */
    IF NOT EXISTS (
        SELECT 1 FROM setting_definitions
        WHERE setting_group_id = @SettingGroupId
          AND code = 'VACUNOS_FECUNDACION_OBSERVACIONES_MAX_LENGTH'
    )
    BEGIN
        INSERT INTO setting_definitions
        (
            setting_group_id, code, name, description,
            data_type, default_value, validation_schema,
            is_required, is_sensitive, is_active,
            created_at, updated_at
        )
        VALUES
        (
            @SettingGroupId,
            'VACUNOS_FECUNDACION_OBSERVACIONES_MAX_LENGTH',
            'Longitud máxima de observaciones de fecundación',
            'Longitud máxima de las observaciones veterinarias en el registro de fecundación.',
            'INT',
            N'500',
            N'{"minimum":1,"maximum":2000}',
            0, 0, 1,
            SYSUTCDATETIME(), SYSUTCDATETIME()
        );
    END;


    /* ========================================================
       3. FEATURES
       ======================================================== */

    /* F01 */
    IF NOT EXISTS (
        SELECT 1 FROM features
        WHERE code = 'MODULE_VACUNOS'
    )
    BEGIN
        INSERT INTO features
        (
            code,
            name,
            description,
            category,
            is_active,
            created_at,
            updated_at
        )
        VALUES
        (
            'MODULE_VACUNOS',
            'Módulo de Vacunos',
            'Habilita o deshabilita el acceso completo al módulo de gestión de vacunos.',
            'Modules',
            1,
            SYSUTCDATETIME(),
            SYSUTCDATETIME()
        );
    END;


    /* F02 */
    IF NOT EXISTS (
        SELECT 1 FROM features
        WHERE code = 'MODULE_VACUNOS_REPRODUCCION'
    )
    BEGIN
        INSERT INTO features
        (
            code,
            name,
            description,
            category,
            is_active,
            created_at,
            updated_at
        )
        VALUES
        (
            'MODULE_VACUNOS_REPRODUCCION',
            'Reproducción de Vacunos',
            'Habilita o deshabilita el submódulo de reproducción de vacunos.',
            'Modules',
            1,
            SYSUTCDATETIME(),
            SYSUTCDATETIME()
        );
    END;


    /* F03 */
    IF NOT EXISTS (
        SELECT 1 FROM features
        WHERE code = 'MODULE_VACUNOS_REPORTES'
    )
    BEGIN
        INSERT INTO features
        (
            code,
            name,
            description,
            category,
            is_active,
            created_at,
            updated_at
        )
        VALUES
        (
            'MODULE_VACUNOS_REPORTES',
            'Reportes de Vacunos',
            'Habilita o deshabilita el submódulo de reportes y gráficos de vacunos.',
            'Modules',
            1,
            SYSUTCDATETIME(),
            SYSUTCDATETIME()
        );
    END;


    /* ========================================================
       4. BUSINESS RULE DEFINITIONS
       ======================================================== */

    /* R01 */
    IF NOT EXISTS (
        SELECT 1 FROM rule_definitions
        WHERE code = 'VACUNOS_ELIMINACION_CONDICIONADA'
    )
    BEGIN
        INSERT INTO rule_definitions
        (
            code,
            name,
            module,
            description,
            condition_schema,
            action_schema,
            is_active,
            created_at,
            updated_at
        )
        VALUES
        (
            'VACUNOS_ELIMINACION_CONDICIONADA',
            'Eliminación condicionada de vacunos',
            'Vacunos',
            'Controla bajo qué condiciones se permite eliminar mediante soft-delete un registro de vacuno.',
            N'{"has_dependents":false,"OR":{"is_duplicate":true,"is_last_duplicate":true}}',
            N'{"action":"soft_delete","audit":true,"reason_required":true}',
            1,
            SYSUTCDATETIME(),
            SYSUTCDATETIME()
        );
    END;


    /* R02 */
    IF NOT EXISTS (
        SELECT 1 FROM rule_definitions
        WHERE code = 'VACUNOS_FECUNDACION_TRAZABILIDAD'
    )
    BEGIN
        INSERT INTO rule_definitions
        (
            code,
            name,
            module,
            description,
            condition_schema,
            action_schema,
            is_active,
            created_at,
            updated_at
        )
        VALUES
        (
            'VACUNOS_FECUNDACION_TRAZABILIDAD',
            'Trazabilidad de fecundación',
            'Vacunos',
            'Al guardar una fecundación exitosa, actualiza automáticamente la trazabilidad del vacuno nacido.',
            N'{"resultado":"Exitosa"}',
            N'{"update_trazabilidad":true,"link_parents":true}',
            1,
            SYSUTCDATETIME(),
            SYSUTCDATETIME()
        );
    END;


    /* R03 */
    IF NOT EXISTS (
        SELECT 1 FROM rule_definitions
        WHERE code = 'VACUNOS_FECUNDACION_PENDIENTE_UNICA'
    )
    BEGIN
        INSERT INTO rule_definitions
        (
            code,
            name,
            module,
            description,
            condition_schema,
            action_schema,
            is_active,
            created_at,
            updated_at
        )
        VALUES
        (
            'VACUNOS_FECUNDACION_PENDIENTE_UNICA',
            'Fecundación pendiente única',
            'Vacunos',
            'Una hembra solo puede tener una fecundación con estado Pendiente de confirmación a la vez.',
            N'{"receptor_sexo":"Hembra","estado_activo":"Pendiente de confirmación"}',
            N'{"block_new_registration":true}',
            1,
            SYSUTCDATETIME(),
            SYSUTCDATETIME()
        );
    END;


    /* ========================================================
       5. CONFIRMACIÓN
       ======================================================== */

    COMMIT TRANSACTION;

    PRINT 'Catálogo de Vacunos insertado correctamente.';

END TRY
BEGIN CATCH

    IF XACT_STATE() <> 0
        ROLLBACK TRANSACTION;

    THROW;

END CATCH;


/* ============================================================
   CONSULTAS DE VERIFICACIÓN
   ============================================================ */

-- Settings
SELECT
    sg.code AS setting_group,
    sd.code,
    sd.data_type,
    sd.default_value,
    sd.validation_schema
FROM setting_groups sg
INNER JOIN setting_definitions sd
    ON sd.setting_group_id = sg.id
WHERE sg.code = 'VACUNOS'
ORDER BY sd.code;


-- Features
SELECT
    code,
    name,
    category,
    is_active
FROM features
WHERE code LIKE 'MODULE_VACUNOS%'
ORDER BY code;


-- Rules
SELECT
    code,
    name,
    module,
    condition_schema,
    action_schema,
    is_active
FROM rule_definitions
WHERE module = 'Vacunos'
ORDER BY code;