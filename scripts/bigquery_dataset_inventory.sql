-- psql variables shared_project and suffix come from the deployment's GCPConfig.
BEGIN READ ONLY;
SET LOCAL statement_timeout = '5s';
WITH targets AS (
 SELECT id, COALESCE(bigquery_project_id, :'shared_project') AS project,
        COALESCE(bigquery_dataset_id, id::text || :'suffix') AS writer,
        id::text || :'suffix' AS generated
   FROM users
)
SELECT id, project, writer, CASE WHEN project = :'shared_project' THEN generated ELSE writer END AS resolver,
       CASE WHEN project <> :'shared_project' THEN 'customer'
            WHEN writer <> generated THEN 'review' ELSE 'same' END AS status
  FROM targets ORDER BY id;
ROLLBACK;
