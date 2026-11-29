/* LOAD: B1, B2 (with SCD) and B3 (with replay). This file loads the data.
   Run once after a reset. To show one batch at a time, select one PART and press F5. */

/* ==================== PART 1 of 3: B1 initial load ==================== */
/* B1: initial full load. */
USE OlistDW_Project;
GO
SET NOCOUNT ON;
SET QUOTED_IDENTIFIER ON;
GO
EXEC etl.usp_RunBatch @BatchID = 1;
EXEC etl.usp_CheckBatch 1;

SELECT SellerKey, SellerID, City, State, OriginalSellerState, ValidFrom, ValidTo, IsCurrent
FROM dw.DimSeller WHERE SellerID = 'LAB_SELLER_01' ORDER BY ValidFrom;

SELECT BatchID, TableName, IssueType, SourceKey, Reason
FROM etl.DataIssue WHERE BatchID = 1 ORDER BY IssueID;
GO

/* ==================== PART 2 of 3: B2 incremental load, SCD, failure and retry ==================== */
/* B2: incremental load with SCD Type 0, 1 and 2, including a failed attempt and a retry. */
USE OlistDW_Project;
GO
SET NOCOUNT ON;
SET QUOTED_IDENTIFIER ON;
GO
PRINT '=== BEFORE B2: seller, category labels, LAB facts ===';
SELECT SellerKey, SellerID, City, State, OriginalSellerState, ValidFrom, ValidTo, IsCurrent
FROM dw.DimSeller WHERE SellerID = 'LAB_SELLER_01' ORDER BY ValidFrom;
SELECT 'star' AS Model, ProductKey, ProductID, CategoryCode, CategoryLabelEN
FROM dw.DimProduct WHERE CategoryCode = N'lab_training';
SELECT 'snowflake' AS Model, CategoryKey, CategoryCode, CategoryLabelEN
FROM sf.DimCategory WHERE CategoryCode = N'lab_training';
SELECT OrderID, ProductKey, SellerKey, ItemSalesAmount, FreightAmount FROM dw.FactSales WHERE IsTestData = 1;
GO
PRINT '=== FAILED ATTEMPT (simulated) ===';
BEGIN TRY
    EXEC etl.usp_RunBatch @BatchID = 2, @SimulateFailure = 1;
END TRY
BEGIN CATCH
    PRINT CONCAT('Expected error: ', ERROR_MESSAGE());
END CATCH;

SELECT RunID, BatchID, Status, ErrorText FROM etl.LoadLog WHERE BatchID = 2;

-- Nothing of B2 may remain after the rollback.
SELECT CheckName, Expected, Actual, IIF(Expected = Actual, 'PASS', 'FAIL') AS Result
FROM (VALUES
 ('Last successful batch', 1, (SELECT LastSuccessfulBatchID FROM etl.LoadState)),
 ('FactSales rows from B2', 0, (SELECT COUNT(*) FROM dw.FactSales WHERE InsertedBatchID = 2)),
 ('Staging orders of B2', 0, (SELECT COUNT(*) FROM stg.Orders WHERE BatchID = 2)),
 ('LAB seller versions', 1, (SELECT COUNT(*) FROM dw.DimSeller WHERE SellerID = 'LAB_SELLER_01'))
) v (CheckName, Expected, Actual);

IF (SELECT LastSuccessfulBatchID FROM etl.LoadState) <> 1
   OR EXISTS (SELECT 1 FROM dw.FactSales WHERE InsertedBatchID = 2)
    THROW 50101, 'Rollback test failed.', 1;
GO
PRINT '=== RETRY ===';
EXEC etl.usp_RunBatch @BatchID = 2;
EXEC etl.usp_CheckBatch 2;
GO
PRINT '=== REPLAY B2: the Type 1 and Type 2 changes must create no extra rows ===';
EXEC etl.usp_RunBatch @BatchID = 2;              -- already successful: skipped
EXEC etl.usp_RunBatch @BatchID = 2, @Force = 1;  -- full processing again
EXEC etl.usp_CheckBatch 2;

IF EXISTS (SELECT 1 FROM etl.LoadLog l JOIN etl.LoadLogDetail d ON d.RunID = l.RunID
           WHERE l.BatchID = 2 AND l.IsForced = 1 AND d.RowsInserted + d.RowsUpdated <> 0)
    THROW 50109, 'B2 replay changed rows.', 1;
GO
PRINT '=== AFTER B2: seller, category labels, LAB facts ===';
SELECT SellerKey, SellerID, City, State, OriginalSellerState, ValidFrom, ValidTo, IsCurrent
FROM dw.DimSeller WHERE SellerID = 'LAB_SELLER_01' ORDER BY ValidFrom;
SELECT 'star' AS Model, ProductKey, ProductID, CategoryCode, CategoryLabelEN
FROM dw.DimProduct WHERE CategoryCode = N'lab_training';
SELECT 'snowflake' AS Model, CategoryKey, CategoryCode, CategoryLabelEN
FROM sf.DimCategory WHERE CategoryCode = N'lab_training';
SELECT OrderID, ProductKey, SellerKey, ItemSalesAmount, FreightAmount FROM dw.FactSales WHERE IsTestData = 1;
SELECT BatchID, TableName, IssueType, SourceKey, Reason
FROM etl.DataIssue WHERE BatchID = 2 ORDER BY IssueID;
GO

/* ==================== PART 3 of 3: B3 late order, correction and replay ==================== */
/* B3: late order + correction. Then replay B3 twice: normal (skipped) and forced (no change). */
USE OlistDW_Project;
GO
SET NOCOUNT ON;
SET QUOTED_IDENTIFIER ON;
GO
EXEC etl.usp_RunBatch @BatchID = 3;
EXEC etl.usp_CheckBatch 3;

SELECT f.OrderID, f.PurchaseTimestamp, f.InsertedBatchID, f.LastBatchID, f.SellerKey, s.State AS SellerState,
       f.ItemSalesAmount, f.FreightAmount
FROM dw.FactSales f JOIN dw.DimSeller s ON s.SellerKey = f.SellerKey
WHERE f.IsTestData = 1 ORDER BY f.OrderID;
GO
PRINT '=== REPLAY B3 ===';
GO
-- Row counts and totals that a replay must not change.
CREATE OR ALTER VIEW etl.vwReplaySnapshot AS
    SELECT v.Item, v.Value FROM (VALUES
     ('DimProduct rows',          (SELECT COUNT(*) FROM dw.DimProduct)),
     ('DimCustomer rows',         (SELECT COUNT(*) FROM dw.DimCustomer)),
     ('DimDeliveryLocation rows', (SELECT COUNT(*) FROM dw.DimDeliveryLocation)),
     ('DimSeller rows',           (SELECT COUNT(*) FROM dw.DimSeller)),
     ('FactSales rows',           (SELECT COUNT(*) FROM dw.FactSales)),
     ('FactSales sales',          (SELECT SUM(ItemSalesAmount) FROM dw.FactSales)),
     ('FactSales freight',        (SELECT SUM(FreightAmount) FROM dw.FactSales)),
     ('FactProductMonth rows',    (SELECT COUNT(*) FROM dw.FactProductMonth)),
     ('FactProductMonth sales',   (SELECT SUM(SalesAmount) FROM dw.FactProductMonth)),
     ('FactProductMonth orders',  (SELECT SUM(DistinctOrderCount) FROM dw.FactProductMonth)),
     ('sf.DimCategory rows',      (SELECT COUNT(*) FROM sf.DimCategory)),
     ('sf.DimProduct rows',       (SELECT COUNT(*) FROM sf.DimProduct)),
     ('Staged records of B3',     (SELECT COUNT(*) FROM etl.vwBatchManifest WHERE BatchID = 3))
    ) v (Item, Value);
GO
CREATE TABLE #Snapshot (Step VARCHAR(10), Item VARCHAR(40), Value DECIMAL(18,2));

INSERT #Snapshot SELECT 'before', Item, Value FROM etl.vwReplaySnapshot;
EXEC etl.usp_RunBatch @BatchID = 3;              -- already successful: skipped
EXEC etl.usp_RunBatch @BatchID = 3, @Force = 1;  -- full processing again: must change nothing
INSERT #Snapshot SELECT 'after', Item, Value FROM etl.vwReplaySnapshot;

SELECT b.Item, b.Value AS BeforeReplay, a.Value AS AfterReplay,
       IIF(a.Value = b.Value, 'PASS', 'FAIL') AS Result
FROM #Snapshot b JOIN #Snapshot a ON a.Item = b.Item AND a.Step = 'after'
WHERE b.Step = 'before';

SELECT l.RunID, d.TargetTable, d.RowsInserted, d.RowsUpdated
FROM etl.LoadLog l JOIN etl.LoadLogDetail d ON d.RunID = l.RunID
WHERE l.BatchID = 3 AND l.IsForced = 1 ORDER BY l.RunID, d.TargetTable;

IF EXISTS (SELECT 1 FROM #Snapshot b JOIN #Snapshot a ON a.Item = b.Item AND a.Step = 'after'
           WHERE b.Step = 'before' AND a.Value <> b.Value)
   OR EXISTS (SELECT 1 FROM etl.LoadLog l JOIN etl.LoadLogDetail d ON d.RunID = l.RunID
              WHERE l.BatchID = 3 AND l.IsForced = 1 AND d.RowsInserted + d.RowsUpdated <> 0)
    THROW 50102, 'Replay test failed.', 1;

EXEC etl.usp_CheckBatch 3;
GO
