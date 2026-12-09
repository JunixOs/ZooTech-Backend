using Bogus;
using Microsoft.Data.SqlClient;
using ZooTechDataSeeder.Infrastructure;

namespace ZooTechDataSeeder.Seeding;

public sealed record CeloSeedResult(int Registros, int Caracteristicas, int CaracteristicasLibres);

/// <summary>
/// Siembra celo_registro y sus tablas asociadas:
///   - celo_registro                       (1 fila por celo detectado)
///   - celo_registro_caracteristica        (PK compuesta registro + code de cat_caracteristica_celo)
///   - celo_registro_caracteristica_libre  (descripcion libre, ocasional)
///
/// SOLO inserta en esas tres tablas. No escribe en cat_estado_celo, cat_caracteristica_celo ni
/// celo_configuracion: los codigos de catalogo y la configuracion se LEEN (CatalogContext).
/// celo_estado_vacuno ya no es tabla sino la vista v_celo_estado_vacuno, que se calcula sola
/// a partir de estos registros.
///
/// Reglas de consistencia de los datos generados:
///   - Solo hembras, con edad minima de primer celo (~15 meses), nunca antes de nacer.
///   - Intervalo entre celos de una misma vaca = dias_ciclo_estandar de celo_configuracion
///     +/- dias_tolerancia_posterior; ~10% de ciclos "saltados" (celo no detectado) duplican
///     el intervalo. Asi nunca hay dos celos separados por menos de un ciclo (ni hay choque
///     con el UNIQUE vacuno_id + fecha_hora).
///   - fecha_hora siempre en el pasado (ck_celo_registro_fecha) y created_at >= fecha_hora.
///   - Algunas vacas no tienen celos registrados (~15%), como en una granja real.
///   - estado_registro_code queda en su DEFAULT 'ACTIVO' (la vista solo cuenta registros activos).
/// </summary>
public static class CeloSeeder
{
    private const int EdadMinimaPrimerCeloDias = 450;

    private static readonly string[] CaracteristicasLibres =
    [
        "Moco cristalino abundante",
        "Mugidos frecuentes",
        "Disminucion de produccion de leche",
        "Menor apetito",
        "Se monta sobre otras vacas",
        "Cola levantada y nerviosismo",
        "Secrecion vaginal filante"
    ];

    private static readonly string[] Observaciones =
    [
        "Celo observado en la manana durante el ordeño",
        "Detectado por el encargado en el corral",
        "Confirmado en la revision de la tarde",
        "Signos leves, se vigila al siguiente dia",
        "Celo marcado, se sugiere servicio"
    ];

    public static CeloSeedResult Seed(SqlConnection conn, List<VacunoInfo> vacunos, List<long> usuarioIds,
        CatalogContext catalogos, int diasHistoria, Faker faker)
    {
        var now = DateTime.UtcNow;
        var startId = conn.GetCurrentMaxId("celo_registro") + 1;
        var ciclo = catalogos.CeloDiasCiclo;
        var tol = catalogos.CeloDiasTolerancia;

        var celoTable = BulkInsertExtensions.NewTable(
            ("codigo", typeof(string)),
            ("fecha_hora", typeof(DateTime)),
            ("vacuno_id", typeof(long)),
            ("encargado_usuario_id", typeof(long)),
            ("observaciones", typeof(string)),
            ("created_by", typeof(long)),
            ("created_at", typeof(DateTime)),
            ("updated_at", typeof(DateTime))
        );
        celoTable.Columns["observaciones"]!.AllowDBNull = true;

        var caractTable = BulkInsertExtensions.NewTable(
            ("celo_registro_id", typeof(long)),
            ("caracteristica_code", typeof(string))
        );

        // celo_registro_caracteristica_libre.id es IDENTITY y nadie lo referencia: se omite.
        var libreTable = BulkInsertExtensions.NewTable(
            ("celo_registro_id", typeof(long)),
            ("descripcion", typeof(string)),
            ("created_at", typeof(DateTime))
        );

        var ventanaInicio = now.AddDays(-diasHistoria);
        long nextId = startId;

        var hembrasElegibles = vacunos.Where(v => v.Sexo == "HEMBRA").ToList();
        foreach (var vaca in hembrasElegibles)
        {
            if (!faker.Random.Bool(0.85f)) continue; // ~15% sin celos registrados

            var primerCeloPosible = vaca.FechaNacimiento.AddDays(EdadMinimaPrimerCeloDias);
            var inicio = primerCeloPosible > ventanaInicio ? primerCeloPosible : ventanaInicio;
            if (inicio >= now) continue; // aun no alcanza la edad de primer celo

            // Primer celo dentro del primer ciclo de la ventana; luego se encadenan ciclos.
            var fecha = inicio.Date.AddDays(faker.Random.Int(0, ciclo - 1));
            while (fecha < now)
            {
                var fechaHora = fecha.AddHours(faker.Random.Int(5, 20)).AddMinutes(faker.Random.Int(0, 59));
                if (fechaHora >= now) break; // ck_celo_registro_fecha: nada en el futuro

                var id = nextId++;
                var encargado = faker.PickRandom(usuarioIds);
                var createdAt = fechaHora.AddMinutes(faker.Random.Int(5, 240));
                if (createdAt > now) createdAt = now;

                celoTable.Rows.Add(
                    $"CEL{id:D8}".Clamp(15),
                    fechaHora,
                    vaca.Id,
                    encargado,
                    faker.Random.Bool(0.25f) ? (object)faker.PickRandom(Observaciones) : DBNull.Value,
                    encargado,
                    createdAt,
                    createdAt
                );

                // 1 a 3 caracteristicas distintas del catalogo (PK compuesta: sin repetidos).
                var cantidad = Math.Min(faker.Random.Int(1, 3), catalogos.CaracteristicaCeloCodes.Count);
                foreach (var code in faker.Random.Shuffle(catalogos.CaracteristicaCeloCodes).Take(cantidad))
                    caractTable.Rows.Add(id, code);

                if (faker.Random.Bool(0.15f))
                    libreTable.Rows.Add(id, faker.PickRandom(CaracteristicasLibres).Clamp(80), createdAt);

                // Proximo celo: un ciclo +/- tolerancia; a veces se salta un ciclo (no detectado).
                var intervalo = ciclo + faker.Random.Int(-tol, tol);
                if (faker.Random.Bool(0.10f)) intervalo *= 2;
                fecha = fecha.AddDays(Math.Max(intervalo, 1));
            }
        }

        // Orden: primero el padre (celo_registro), luego los hijos que lo referencian por FK.
        conn.BulkInsert("celo_registro", celoTable);
        conn.BulkInsert("celo_registro_caracteristica", caractTable);
        conn.BulkInsert("celo_registro_caracteristica_libre", libreTable);

        return new CeloSeedResult(celoTable.Rows.Count, caractTable.Rows.Count, libreTable.Rows.Count);
    }
}
