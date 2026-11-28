-- =====================================================================
-- 023: Manufacture date on batches + "Last Stock Update" support
--  1. manufacture_date column on inventory_batches & purchase_items
--  2. create_purchase_invoice saves manufacture_date and logs a
--     'purchase' row in stock_movements
--  3. get_last_stock_movements(): latest movement per branch+medicine
-- Safe to re-run.
-- =====================================================================

ALTER TABLE public.inventory_batches ADD COLUMN IF NOT EXISTS manufacture_date DATE;
ALTER TABLE public.purchase_items    ADD COLUMN IF NOT EXISTS manufacture_date DATE;

CREATE OR REPLACE FUNCTION public.create_purchase_invoice(
    p_branch_id UUID,
    p_supplier_id UUID,
    p_supplier_invoice_number VARCHAR,
    p_invoice_date DATE,
    p_items JSONB, -- Array of { medicine_id: UUID, batch_number: string, expiry_date: date, quantity_units: number, pieces_per_unit: number, free_quantity_units: number, purchase_rate: number, mrp: number, gst_rate: number, discount_percent: number }
    p_bill_image_url TEXT DEFAULT NULL,
    p_notes TEXT DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
    v_user_id UUID;
    v_purchase_id UUID;
    v_item RECORD;
    v_med RECORD;
    v_total_pieces BIGINT;
    v_line_gross NUMERIC(12, 2);
    v_line_taxable NUMERIC(12, 2);
    v_line_gst NUMERIC(12, 2);
    v_line_total NUMERIC(12, 2);
    v_subtotal NUMERIC(12, 2) := 0.00;
    v_total_gst NUMERIC(12, 2) := 0.00;
    v_grand_total NUMERIC(12, 2) := 0.00;
    v_supplier RECORD;
    v_batch_balance BIGINT;
BEGIN
    v_user_id := auth.uid();
    SELECT * INTO v_supplier FROM public.suppliers WHERE id = p_supplier_id FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Supplier not found';
    END IF;

    INSERT INTO public.purchase_invoices (
        branch_id,
        supplier_id,
        supplier_invoice_number,
        invoice_date,
        bill_image_url,
        notes,
        created_by
    ) VALUES (
        p_branch_id,
        p_supplier_id,
        p_supplier_invoice_number,
        p_invoice_date,
        p_bill_image_url,
        p_notes,
        v_user_id
    ) RETURNING id INTO v_purchase_id;

    FOR v_item IN SELECT * FROM jsonb_to_recordset(p_items) AS x(
        medicine_id UUID,
        batch_number VARCHAR,
        manufacture_date DATE,
        expiry_date DATE,
        quantity_units NUMERIC,
        pieces_per_unit INT,
        free_quantity_units NUMERIC,
        purchase_rate NUMERIC,
        mrp NUMERIC,
        gst_rate NUMERIC,
        discount_percent NUMERIC
    )
    LOOP
        IF v_item.manufacture_date IS NOT NULL AND v_item.manufacture_date >= v_item.expiry_date THEN
            RAISE EXCEPTION 'Manufacturing date must be earlier than expiry date (batch %)', v_item.batch_number;
        END IF;

        SELECT * INTO v_med FROM public.medicine_master WHERE id = v_item.medicine_id;
        v_total_pieces := ROUND((v_item.quantity_units + COALESCE(v_item.free_quantity_units, 0)) * v_item.pieces_per_unit);

        v_line_gross := ROUND(v_item.quantity_units * v_item.purchase_rate, 2);
        IF v_item.discount_percent > 0 THEN
            v_line_gross := ROUND(v_line_gross * (1.0 - (v_item.discount_percent / 100.0)), 2);
        END IF;

        v_line_taxable := v_line_gross;
        v_line_gst := ROUND(v_line_taxable * (v_item.gst_rate / 100.0), 2);
        v_line_total := v_line_taxable + v_line_gst;

        v_subtotal := v_subtotal + v_line_taxable;
        v_total_gst := v_total_gst + v_line_gst;
        v_grand_total := v_grand_total + v_line_total;

        INSERT INTO public.purchase_items (
            purchase_invoice_id,
            medicine_id,
            batch_number,
            manufacture_date,
            expiry_date,
            quantity_units,
            pieces_per_unit,
            total_pieces,
            free_quantity_units,
            purchase_rate,
            mrp,
            discount_percent,
            gst_rate,
            taxable_amount,
            gst_amount,
            total_amount
        ) VALUES (
            v_purchase_id,
            v_item.medicine_id,
            v_item.batch_number,
            v_item.manufacture_date,
            v_item.expiry_date,
            v_item.quantity_units,
            v_item.pieces_per_unit,
            v_total_pieces,
            COALESCE(v_item.free_quantity_units, 0),
            v_item.purchase_rate,
            v_item.mrp,
            COALESCE(v_item.discount_percent, 0),
            v_item.gst_rate,
            v_line_taxable,
            v_line_gst,
            v_line_total
        );

        -- Upsert into inventory_batches
        INSERT INTO public.inventory_batches (
            branch_id,
            medicine_id,
            batch_number,
            manufacture_date,
            expiry_date,
            stock_pieces,
            mrp,
            purchase_rate
        ) VALUES (
            p_branch_id,
            v_item.medicine_id,
            v_item.batch_number,
            v_item.manufacture_date,
            v_item.expiry_date,
            v_total_pieces,
            v_item.mrp,
            v_item.purchase_rate
        )
        ON CONFLICT (branch_id, medicine_id, batch_number) DO UPDATE
        SET stock_pieces = public.inventory_batches.stock_pieces + v_total_pieces,
            mrp = EXCLUDED.mrp,
            purchase_rate = EXCLUDED.purchase_rate,
            expiry_date = EXCLUDED.expiry_date,
            manufacture_date = COALESCE(EXCLUDED.manufacture_date, public.inventory_batches.manufacture_date),
            version = public.inventory_batches.version + 1,
            updated_at = NOW();

        -- Record the purchase in the stock ledger (drives "Last Stock Update")
        SELECT stock_pieces INTO v_batch_balance
        FROM public.inventory_batches
        WHERE branch_id = p_branch_id
          AND medicine_id = v_item.medicine_id
          AND batch_number = v_item.batch_number;

        INSERT INTO public.stock_movements (
            branch_id,
            medicine_id,
            movement_type,
            quantity_pieces,
            unit_used,
            unit_quantity,
            balance_after_pieces,
            batch_number,
            expiry_date,
            reference_id,
            notes,
            performed_by
        ) VALUES (
            p_branch_id,
            v_item.medicine_id,
            'purchase',
            v_total_pieces,
            'strip',
            v_item.quantity_units + COALESCE(v_item.free_quantity_units, 0),
            COALESCE(v_batch_balance, v_total_pieces),
            v_item.batch_number,
            v_item.expiry_date,
            p_supplier_invoice_number,
            'Purchase bill ' || p_supplier_invoice_number,
            v_user_id
        );

        -- Update catalog purchase cost
        UPDATE public.medicine_master
        SET purchase_cost = v_item.purchase_rate,
            mrp = GREATEST(mrp, v_item.mrp),
            updated_at = NOW()
        WHERE id = v_item.medicine_id;
    END LOOP;

    UPDATE public.purchase_invoices
    SET subtotal_taxable = v_subtotal,
        total_gst = v_total_gst,
        total_amount = v_grand_total
    WHERE id = v_purchase_id;

    -- Update supplier ledger & balance
    UPDATE public.suppliers
    SET current_balance = current_balance + v_grand_total,
        version = version + 1,
        updated_at = NOW()
    WHERE id = p_supplier_id;

    INSERT INTO public.supplier_ledger (
        business_id,
        supplier_id,
        entry_type,
        reference_id,
        debit_amount,
        credit_amount,
        balance_after,
        notes,
        created_by
    ) VALUES (
        v_supplier.business_id,
        p_supplier_id,
        'purchase',
        p_supplier_invoice_number,
        0.00,
        v_grand_total,
        v_supplier.current_balance + v_grand_total,
        'Purchase bill ' || p_supplier_invoice_number,
        v_user_id
    );

    RETURN jsonb_build_object(
        'success', true,
        'purchase_id', v_purchase_id,
        'total_amount', v_grand_total
    );
END;
$$;

CREATE OR REPLACE FUNCTION public.get_last_stock_movements(p_branch_id UUID DEFAULT NULL)
RETURNS SETOF public.stock_movements
LANGUAGE sql
STABLE
SECURITY INVOKER
SET search_path = public, pg_temp
AS $$
    SELECT DISTINCT ON (sm.branch_id, sm.medicine_id) sm.*
    FROM public.stock_movements sm
    WHERE p_branch_id IS NULL OR sm.branch_id = p_branch_id
    ORDER BY sm.branch_id, sm.medicine_id, sm.created_at DESC;
$$;

GRANT EXECUTE ON FUNCTION public.get_last_stock_movements(UUID) TO authenticated;

NOTIFY pgrst, 'reload schema';
