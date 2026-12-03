include { ENCODE_READS_WITH_BQTOOLS } from '../../../modules/local/encode_reads_with_bqtools'
include { CONCATENATE_CBQS_WITH_BQTOOLS } from '../../../modules/local/concatenate_cbqs_with_bqtools'
include { FILTER_READS_WITH_DEACON   } from '../../../modules/local/filter_reads_with_deacon'
include { SKETCH_READS_WITH_SYLPH    } from '../../../modules/local/sketch_reads_with_sylph'
include { PROFILE_READS_WITH_SYLPH   } from '../../../modules/local/profile_reads_with_sylph'
include { SUMMARIZE_SYLPH_TAXONOMY   } from '../../../modules/local/summarize_sylph_taxonomy'
include { RENDER_SYLPH_TAXONOMY_WITH_KRONA } from '../../../modules/local/render_sylph_taxonomy_with_krona'
include { RENDER_COMBINED_SYLPH_TAXONOMY_WITH_KRONA } from '../../../modules/local/render_combined_sylph_taxonomy_with_krona'
include { QUERY_READS_WITH_SKOPE      } from '../../../modules/local/query_reads_with_skope'

workflow SCREEN_READ_SETS {
    take:
    input_reads
    deacon_references
    sylph_references
    sylph_taxonomy
    skope_references

    main:
    ch_deacon_gate = deacon_references
        .map { reference, index -> true }
        .first()

    ch_deacon_input_reads = input_reads
        .combine(ch_deacon_gate)
        .map { meta, reads, enabled -> tuple(meta, reads) }

    ch_deacon_reads_by_encoding = ch_deacon_input_reads
        .branch { meta, reads ->
            cbq: params.deacon_read_encoding == 'cbq'
            fastq: true
        }

    ENCODE_READS_WITH_BQTOOLS(ch_deacon_reads_by_encoding.cbq)

    ch_cbqs_by_cardinality = ENCODE_READS_WITH_BQTOOLS.out.encodings
        .branch { meta, cbqs ->
            singleton: cbqs.size() == 1
            multiple: true
        }

    CONCATENATE_CBQS_WITH_BQTOOLS(ch_cbqs_by_cardinality.multiple)

    ch_deacon_encodings = ch_deacon_reads_by_encoding.fastq
        .mix(
            ch_cbqs_by_cardinality.singleton,
            CONCATENATE_CBQS_WITH_BQTOOLS.out.encodings.map { meta, cbq -> tuple(meta, [cbq]) },
        )

    ch_deacon_jobs = ch_deacon_encodings
        .combine(deacon_references)
        .map { meta, reads, reference, index ->
            tuple(meta, reference, reads, index)
        }

    FILTER_READS_WITH_DEACON(ch_deacon_jobs)

    ch_filtered_reads = FILTER_READS_WITH_DEACON.out.reads
        .filter { meta, reference, reads, summary, has_reads ->
            has_reads == 'true'
        }
        .map { meta, reference, reads, summary, has_reads ->
            tuple(
                meta + [
                    read_set: 'deacon_filtered',
                    deacon_id: reference.id,
                ],
                [reads],
            )
        }

    ch_read_sets_by_source = input_reads
        .map { meta, reads -> tuple('input', meta, reads) }
        .mix(
            ch_filtered_reads.map { meta, reads ->
                tuple("deacon:${meta.deacon_id}", meta, reads)
            }
        )

    ch_sylph_routes = sylph_references.flatMap { sample_sketch, reference, database ->
        def sources = (reference.read_sets.input ? ['input'] : []) +
            (reference.read_sets.deacon_filtered ?: []).collect { deacon_id -> "deacon:${deacon_id}" }

        sources.collect { source -> tuple(source, sample_sketch, reference, database) }
    }

    ch_selected_sylph_reads = ch_read_sets_by_source
        .combine(ch_sylph_routes, by: 0)

    ch_sylph_sketch_jobs = ch_selected_sylph_reads
        .map { source, meta, reads, sample_sketch, reference, database ->
            tuple(sample_sketch, meta, reads)
        }
        .unique()

    SKETCH_READS_WITH_SYLPH(ch_sylph_sketch_jobs)

    ch_sylph_profile_routes = ch_selected_sylph_reads
        .map { source, meta, reads, sample_sketch, reference, database ->
            tuple([sample_sketch, meta], reference, database)
        }

    ch_sylph_sketches_by_route = SKETCH_READS_WITH_SYLPH.out.sketches
        .map { sample_sketch, meta, sketch -> tuple([sample_sketch, meta], sketch) }

    ch_sylph_profile_jobs = ch_sylph_sketches_by_route
        .combine(ch_sylph_profile_routes, by: 0)
        .map { route, sketch, reference, database ->
            tuple(route[1], reference, sketch, database)
        }

    PROFILE_READS_WITH_SYLPH(ch_sylph_profile_jobs)

    ch_sylph_profiles = PROFILE_READS_WITH_SYLPH.out.profiles
        .filter { meta, reference, profile, has_profile_rows ->
            has_profile_rows == 'true'
        }
        .map { meta, reference, profile, has_profile_rows ->
            tuple(meta, reference, profile)
        }

    ch_sylph_profiles_by_reference = ch_sylph_profiles.map { meta, reference, profile ->
        tuple(reference.id, meta, reference, profile)
    }

    ch_sylph_taxonomy_by_reference = sylph_taxonomy.map { reference, sources, taxonomy_metadata ->
        tuple(reference.id, taxonomy_metadata)
    }

    ch_sylph_taxonomy_jobs = ch_sylph_profiles_by_reference
        .combine(ch_sylph_taxonomy_by_reference, by: 0)
        .map { reference_id, meta, reference, profile, taxonomy_metadata ->
            tuple(meta, reference, profile, taxonomy_metadata)
        }

    SUMMARIZE_SYLPH_TAXONOMY(ch_sylph_taxonomy_jobs)

    ch_krona_jobs = SUMMARIZE_SYLPH_TAXONOMY.out.taxonomy_profiles
        .filter { meta, reference, taxonomy_profile -> reference.taxonomy?.krona != false }

    RENDER_SYLPH_TAXONOMY_WITH_KRONA(ch_krona_jobs)

    ch_krona_by_reference = RENDER_SYLPH_TAXONOMY_WITH_KRONA.out.contributions
        .map { meta, reference, contribution ->
            def read_set_name = meta.read_set == 'input' ? 'input' : "deacon-${meta.deacon_id}"
            tuple(reference.id, reference, "${meta.id}__${read_set_name}", contribution)
        }
        .groupTuple(by: 0)
        .map { reference_id, references, labels, contributions ->
            def ordered = [labels, contributions].transpose().sort { left, right -> left[0] <=> right[0] }
            tuple(references[0], ordered*.getAt(0), ordered*.getAt(1))
        }

    RENDER_COMBINED_SYLPH_TAXONOMY_WITH_KRONA(ch_krona_by_reference)

    ch_skope_routes = skope_references.flatMap { reference, query_index ->
        def sources = (reference.read_sets.input ? ['input'] : []) +
            (reference.read_sets.deacon_filtered ?: []).collect { deacon_id -> "deacon:${deacon_id}" }

        sources.collect { source -> tuple(source, reference, query_index) }
    }

    ch_requested_deacon_sources = ch_sylph_routes
        .map { source, sample_sketch, reference, database -> source }
        .mix(
            ch_skope_routes.map { source, reference, query_index -> source }
        )
        .filter { source -> source != 'input' }
        .unique()
        .map { source -> tuple(source, true) }

    ch_available_deacon_sources = deacon_references
        .map { reference, index -> tuple("deacon:${reference.id}", true) }

    ch_requested_deacon_sources
        .join(ch_available_deacon_sources, by: 0, remainder: true)
        .filter { source, requested, available ->
            requested != null && available == null
        }
        .view { source, requested, available ->
            "WARN: Search reference specifications select unavailable ${source}; no tasks will be created for that selection."
        }

    ch_skope_jobs = ch_read_sets_by_source
        .combine(ch_skope_routes, by: 0)
        .map { source, meta, reads, reference, query_index ->
            tuple(meta, reference, reads, query_index)
        }

    QUERY_READS_WITH_SKOPE(ch_skope_jobs)

    emit:
    deacon = FILTER_READS_WITH_DEACON.out.reads
    filtered_reads = ch_filtered_reads
    read_sets = ch_read_sets_by_source
        .map { source, meta, reads -> tuple(meta, reads) }
    sylph = PROFILE_READS_WITH_SYLPH.out.profiles
    sylph_profiles = ch_sylph_profiles
    sylph_taxonomy = SUMMARIZE_SYLPH_TAXONOMY.out.taxonomy_profiles
    sylph_krona = RENDER_SYLPH_TAXONOMY_WITH_KRONA.out.charts
    sylph_krona_combined = RENDER_COMBINED_SYLPH_TAXONOMY_WITH_KRONA.out.charts
    skope = QUERY_READS_WITH_SKOPE.out.results
}
