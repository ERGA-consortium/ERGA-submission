**README**

The scripts get_ENA_xml_files.py and get_umbrella_xml.py work with python3, the only additional requirements are the modules JINJA2 and pandas. 

The script submit_metadata.sh needs **bash 4 or newer** (it uses associative arrays). macOS ships bash 3.2 as `/bin/bash`; install a newer one (e.g. `brew install bash`) and make sure it comes first on your PATH, or run the script with it explicitly (e.g. `/opt/homebrew/bin/bash submit_metadata.sh ...`).

The script ***submit_metadata.sh*** takes the metadata tabular file and parses it in order to: 

1. Create any necessary virtual samples (if you run the script with the "-m submit" option, it will take care of the submission of the virtual sample to BioSamples).
2. Update the input metadata tabular file to refer to the virtual samples that were just created (when necessary) and to add the "Library construction protocol" to the HiC lines (default is Omni-C, please change it with -l option if necessary). The protocol is written to the `lib_attr` column as `LIBRARY_CONSTRUCTION_PROTOCOL: <protocol>`, so it ends up in the experiment's `LIBRARY_DESCRIPTOR`. The input table must therefore have a `lib_attr` column; leave it as `-` for HiC lines, since the script overwrites it.
3. Run the get_ENA_xml_files.py script to produce the xml files. For a phased assembly give `-H 2` (one study for hap1 and one for hap2, with the ToLID in their titles); if another institute made the assembly, `-C "Their centre name"` makes it the assembly studies' center_name, with the table's center as broker_name. Besides `tolid.study.xml` with all the studies, each study is also written to its own file named by its alias (e.g. `tolid_data.study.xml`, `tolid_genome_assembly.study.xml`), so the studies can be submitted separately with different release dates. 

It takes as input a config file in yaml format with your ENA Webin credentials (see templates/config.yaml).


**Samples: tissue, extract and pooled BioSamples**

Every experiment must point to the BioSample of the material that was actually sequenced. Often only a specimen-level BioSample exists (the whole organism, from the sample collector). Then register one sample per tissue or extract, derived from the specimen, and a pooled ("virtual") sample for any library made from several of them. `biosamples/derive_biosamples.py` does this through the EMBL-EBI BioSamples API. Samples registered this way are public as soon as they are submitted; samples registered through ENA Webin stay private until read data refers to them.

1. Write a table with one row per sample (tab-separated; `-` = empty):

   | alias | accession | derived_from | composed_of | organism_part | libraries | title | description | comment |
   |---|---|---|---|---|---|---|---|---|
   | rScePer1_spleen_DNA | - | SAMEA117984661 | - | SPLEEN | 0551AK,0004AK | - | - | DNA for ONT + WGS |
   | rScePer1_heart_HiC | - | SAMEA117984661 | - | HEART | BA5556 | - | - | |
   | CN19411.3 | SAMEA122924854 | - | - | MUSCLE | 7929AK | - | - | already registered |
   | rXxx1_brain_RNA | - | SAMEA... | - | BRAIN | - | - | - | pool member |
   | rXxx1_liver_RNA | - | SAMEA... | - | LIVER | - | - | - | pool member |
   | rXxx1_RNA_pool | - | - | rXxx1_brain_RNA,rXxx1_liver_RNA | - | 1234AK | - | - | pooled library |

   - `derived_from`: a derived sample. Its collection metadata is copied from the parent, and it gets `sample derived from` and a "derived from" relationship.
   - `composed_of`: a pool. It takes accessions, or aliases of rows above it, and they are listed in the pool's `composed of` attribute (a pool gets no "derived from"). A pooled library goes on the pool row only.
   - `accession`: a sample that already exists. Nothing is created for it, but it fills the runs table and can be a pool member.
   - `libraries`: the library names (as in the runs table) whose runs belong to the sample.
   - Any other column (e.g. `sex`, `lifestage`) overrides the value copied from the parent. `title` and `description` get defaults, and `comment` is ignored.

   At CNAG, `lims_biosample_table.py` in [cnag-aat/scripts](https://github.com/cnag-aat/scripts) drafts this table from the LIMS. Review the draft before submitting.
2. Check it. This builds the JSON from the parents and validates it, and needs no login. With `--runs`, it also writes `<runs>.biosamples.tsv`: your runs table with `biosample_accession` filled in, with not-yet-registered samples shown as `<alias>`.
   - ``get_submission_xmls/biosamples/derive_biosamples.py -o biosamples --runs runs.tsv samples.tsv``
3. Register on the test server, then for real. Credentials are read as for ena_submit.sh (`-p NAME`, default CNAG). New accessions are appended to `biosamples/biosamples.<test|prod>.tsv`, so a rerun skips samples already registered.
   - ``get_submission_xmls/biosamples/derive_biosamples.py --submit -o biosamples --runs runs.tsv samples.tsv``
   - ``get_submission_xmls/biosamples/derive_biosamples.py --submit --prod -o biosamples --runs runs.tsv samples.tsv``
4. Use `biosamples/runs.biosamples.tsv` as the input of submit_metadata.sh. It has no comma-separated sample lists, so submit_metadata.sh makes no virtual sample of its own. Give the Hi-C protocol with `-l` (e.g. `-l "Arima High Coverage HiC"`, which is what CNAG LIMS calls "HiC"): the default, Omni-C, overwrites `lib_attr` on Hi-C lines.

**Correcting samples already in ENA**

`biosamples/fix_ena_samples.py` fetches samples registered in ENA (with the Webin login, so private ones too), corrects attributes, and writes one SAMPLE_SET XML of the samples that changed, to send with `ena_submit.sh --modify`. By default it copies latitude and longitude from each sample's parent: its `sample derived from` attribute, or the SAMEA... named after "derived from" in its description. `--from-parent TAG,...` copies other attributes; `--set TAG=VALUE` and `--drop TAG` set or remove attributes. It sends nothing and prints old -> new for every change. Accessions come from the command line, or from a Webin samples report with `-f report.csv --match REGEX` (matched on alias/title).

- ``get_submission_xmls/biosamples/fix_ena_samples.py -f samples-report.csv --match 'CN19411|rTimLep1' -o samples.fix.xml``
- ``get_submission_xmls/ena_submit.sh --modify samples.fix.xml`` (test server), then the same with `--prod`

**Submit your project**

If you plan to submit your data using these scripts, you would need to complete the following steps. 
1. Get a tabular file with the metadata of your runs (see examples/ directory to get an idea of how to make your runs table).
2. Transfer all the reads to your account space in the ENA (see ``https://ena-docs.readthedocs.io/en/latest/submit/fileprep/upload.html`` for more info)
3. Run the submit_metadata.sh script found in this repository
4. Submit the obtained xml files with the ena_submit.sh script found in this repository. It detects the type of each xml file, writes the submission.xml for you and saves the ENA receipt. It uses the ENA test server unless you add `--prod`, so try it there first:
   - ``get_submission_xmls/ena_submit.sh tolid.study.xml tolid.exp.xml tolid.runs.xml`` (test server, nothing is kept)
   - ``get_submission_xmls/ena_submit.sh --prod tolid.study.xml tolid.exp.xml tolid.runs.xml`` (real submission)

   To release the reads now and keep the assembly project private, submit the studies separately (use either the per-study files or `tolid.study.xml`, not both):
   - ``get_submission_xmls/ena_submit.sh --prod --release tolid_data.study.xml tolid.exp.xml tolid.runs.xml``
   - ``get_submission_xmls/ena_submit.sh --prod tolid_genome_assembly.study.xml`` (held for 2 months by default)

   By default the data is kept private for 2 months, as in ENA. Use `--release` to release it immediately, or `--hold YYYY-MM-DD` / `--hold-for 6m` (or `1y`, `90d`, etc.; at most 2 years) for another date. The receipt lists the new accessions, including the data and assembly project accessions needed for the umbrella in step 5.

   To release something already submitted, or change its hold date, give its accessions instead of XML files: ``get_submission_xmls/ena_submit.sh --prod --release -a PRJEB12345`` or ``--hold-for 6m -a PRJEB12345,PRJEB67890``. Only a submission.xml with `<RELEASE target="..."/>` (or `<HOLD target=... HoldUntilDate=...>`) is sent; use the account that owns the objects. `--release`/`--hold` cannot be combined with `--modify`, because ENA needs the accession for that: submit the MODIFY first, then release with `-a`.

   Credentials: put each Webin account's username and password in a file in `~/.ena`, in the same format as templates/config.yaml (e.g. `~/.ena/CNAG.yaml`, `chmod 600`). Choose the account with `-p NAME` (default CNAG) or `-p path/to/config.yaml`; the same file can be given to submit_metadata.sh with `-c`. Run `ena_submit.sh -h` for all options.
5. Run the get_umbrella_xml_ENA.py script found in this repository
6. Submit the umbrella with ena_submit.sh, using the account that owns it (e.g. `-p CBP` or `-p ERGA`):
   - New umbrella: ``get_submission_xmls/ena_submit.sh -p CBP --prod --release umbrella.xml`` (without `--release` it is held private for 2 months).
   - Add children to an existing umbrella: give an umbrella XML with the alias the umbrella was registered with (get_umbrella_xml_ENA.py puts the date in the alias, so keep the original one), listing only the new children; existing children don't need to be repeated. Either send it as it is with ``get_submission_xmls/ena_submit.sh -p ERGA --prod --modify umbrella_update.xml``, or let `--child` fill in the children: ``get_submission_xmls/ena_submit.sh -p ERGA --prod --child PRJEB12345 umbrella.xml`` replaces the children in the XML (or adds them if it has none) and submits with MODIFY. Several can be added at once: `--child PRJEB1,PRJEB2` or `--child PRJEB1 --child PRJEB2`. Instead of an XML file you can give the umbrella's accession, and its XML, as registered, is fetched from ENA: ``get_submission_xmls/ena_submit.sh -p ERGA --prod --child PRJEB12345 PRJEB99999`` (the last accession is the umbrella). Prefer this for umbrellas with publications: MODIFY keeps the existing children, but replaces the links, so an older local XML without the `PUBMED` links would remove them.
   - Add a publication to an existing umbrella (or any other project of the account): ``get_submission_xmls/ena_submit.sh --prod --pubmed 43154102 PRJEB77820``. The project's XML is fetched from ENA, the PubMed ID is added to it as a `PUBMED` link in `PROJECT_LINKS`, and it is submitted with MODIFY. Links already registered are kept, and PubMed IDs already there are skipped. Several can be added at once (`--pubmed 111,222`), a project XML file can be given instead of the accession, and it can be combined with `--child`. Use the account that owns the project (`-p`), and try it without `--prod` first; add `--dry-run` to see the XML without sending it. The XML is always fetched from the production server, but the test server may not know very recent projects.
   - Release a held umbrella: ``get_submission_xmls/ena_submit.sh -p CBP --prod --release -a PRJEB12345`` (the umbrella's own accession).

   Before sending, ena_submit.sh checks that every XML is well-formed, and that an umbrella XML has one project with an alias or accession, a title, and child accessions that look like PRJEB12345 (so leftover placeholders are caught).

**USAGE**

```
 bash get_submission_xmls/submit_metadata.sh -h

This script processes a tsv file with the metadata for submission to the ENA, registers a RNA-seq virtual sample if necessary and produces xml files to submit your data.

Syntax: submit_metadata.sh [-t arg|c arg|m arg|p arg|l arg|h]
options:
-t     Input tsv file.
-c     Config yaml file with your ENA WEBIN username and password.
-m     Mode (validate or submit). Default: validate
-a     Data project accession number, if already registered
-p     Project name (eg. ERGA-BGE, CBP, EASI, ERGA-pilot, other). Default: ERGA-BGE
-l     HiC library construction protocol. Default: Omni-C
-H     Number of haplotype assemblies, one assembly study each (e.g. 2: hap1 and hap2). Default: the table's haplotypes column, else one assembly study
-C     center_name for the assembly studies when another institute made the assembly (the table's center becomes broker_name)
-h     Print this Help.
```



```
    ./get_submission_xmls

usage: get_ENA_xml_files.py [-h] -f FILES [-p {ERGA-BGE,CBP,ERGA-pilot,EASI,other}] [-x {all,study,experiment,runs} [{all,study,experiment,runs} ...]] -o OUT_PREFIX [-a ACCESSION] [-s {all,data,assembly} [{all,data,assembly} ...]]

options:
  -h, --help            show this help message and exit
  -f FILES, --files FILES
                        TABLE file with appropriate headers
  -p {ERGA-BGE,CBP,ERGA-pilot,EASI,other}, --project {ERGA-BGE,CBP,ERGA-pilot,EASI,other}
                        project
  -x {all,study,experiment,runs} [{all,study,experiment,runs} ...], --xml {all,study,experiment,runs} [{all,study,experiment,runs} ...]
                        specify which xml files do you want
  -o OUT_PREFIX, --out_prefix OUT_PREFIX
                        prefix to add to output files
  -a ACCESSION, --accession ACCESSION
                        project accession number, if already existing
  -s {all,data,assembly} [{all,data,assembly} ...], --study_sub {all,data,assembly} [{all,data,assembly} ...]
                        specify which studies you need to create


```


```
./get_submission_xmls/get_umbrella_xml_ENA.py -h

usage: get_umbrella_xml_ENA.py [-h] [-p {ERGA-BGE,CBP,ERGA-pilot,EASI,other}]
                               [-c CENTER] [-n NAME]
                               [--sample-ambassador SAMPLE_AMBASSADOR] -t
                               TOLID -s SPECIES -x TAXON_ID -a
                               CHILDREN_ACCESSIONS [CHILDREN_ACCESSIONS ...]

options:
  -h, --help            show this help message and exit
  -p {ERGA-BGE,CBP,ERGA-pilot,EASI,other}, --project {ERGA-BGE,CBP,ERGA-pilot,EASI,other}
                        project
  -c CENTER, --center CENTER
                        center name
  -n NAME, --name NAME  common name
  --sample-ambassador SAMPLE_AMBASSADOR
                        Sample ambassador for ERGA-pilot projects
  -t TOLID, --tolid TOLID
                        tolid
  -s SPECIES, --species SPECIES
                        species scientific name
  -x TAXON_ID, --taxon_id TAXON_ID
                        species taxon_id
  -a CHILDREN_ACCESSIONS [CHILDREN_ACCESSIONS ...], --children_accessions CHILDREN_ACCESSIONS [CHILDREN_ACCESSIONS ...]
                        species scientific name
```

**EXAMPLES**

- Leiobunum_subalpinum, ERGA-BGE:
``  bash submit_metadata.sh -t examples/qqLeiSuba.BGE.runs.tsv  -c config.yaml -m validate -p ERGA-BGE -l Omni-C ``



**UMBRELLA**

For BGE projects, the umbrella can be created by the administrators of the BGE ENA account or by the person submitting the data. The script to create umbrella projects is provided, but please, only use it if you want to be responsible to add all the children projects. If you would prefer not to be in charge of that, we are happy to take care of it. 

- Example: ~/bin/get_umbrella_xml_ENA.py -s "Phakellia ventilabrum" -t odPhaVent2 -n "the chalice sponge"  -p ERGA-pilot -a PRJEB70435 PRJEB70436 -x 942649 --sample-ambassador "Ana Riesgo (Spain)"


